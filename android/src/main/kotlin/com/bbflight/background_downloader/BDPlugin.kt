package com.bbflight.background_downloader

import android.annotation.SuppressLint
import android.app.Activity
import android.app.job.JobInfo
import android.app.job.JobScheduler
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.Manifest
import android.content.pm.PackageManager
import androidx.core.content.ContextCompat
import android.os.PersistableBundle
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.edit
import androidx.preference.PreferenceManager
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import com.bbflight.background_downloader.BDPlugin.Companion.backgroundChannel
import com.bbflight.background_downloader.TaskWorker.Companion.processStatusUpdate
import com.bbflight.background_downloader.TaskWorker.Companion.taskToJsonString
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File
import java.lang.Long.min
import java.net.MalformedURLException
import java.net.URL
import java.net.URLDecoder
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantReadWriteLock
import kotlin.concurrent.read
import kotlin.concurrent.write
import androidx.work.OneTimeWorkRequest


/**
 * Custom exception for method call errors
 */
class MethodCallException(val errorCode: String, val errorMessage: String?, val errorDetails: Any?) :
    Exception(errorMessage)

/**
 * Entry-point for Android native side of the plugin
 *
 * Manages the WorkManager task queue and the interface to Dart. Actual work is done in
 * [TaskWorker]
 */
@Suppress("ConstPropertyName")
class BDPlugin : FlutterPlugin, MethodCallHandler, ActivityAware,
    PluginRegistry.ActivityResultListener,
    PluginRegistry.RequestPermissionsResultListener {
    companion object {
        const val TAG = "BackgroundDownloader"
        const val keyTasksMap = "com.bbflight.background_downloader.taskMap.v2"
        const val keyResumeDataMap = "com.bbflight.background_downloader.resumeDataMap.v2"
        const val keyStatusUpdateMap = "com.bbflight.background_downloader.statusUpdateMap.v2"
        const val keyProgressUpdateMap = "com.bbflight.background_downloader.progressUpdateMap.v2"
        const val keyRequireWiFi =
            "com.bbflight.background_downloader.requireWifi"
        const val keyCallbackDispatcherRawHandle =
            "com.bbflight.background_downloader.callbackDispatcherRawHandle"
        const val keyLogicalTaskHandlers =
            "com.bbflight.background_downloader.logicalTaskHandlers"
        const val keyConfigForegroundFileSize =
            "com.bbflight.background_downloader.config.foregroundFileSize"
        const val keyConfigProxyAddress = "com.bbflight.background_downloader.config.proxyAddress"
        const val keyConfigProxyPort = "com.bbflight.background_downloader.config.proxyPort"
        const val keyConfigRequestTimeout =
            "com.bbflight.background_downloader.config.requestTimeout"
        const val keyConfigCheckAvailableSpace =
            "com.bbflight.background_downloader.config.checkAvailableSpace"
        const val keyConfigUseCacheDir = "com.bbflight.background_downloader.config.useCacheDir"
        const val keyConfigUseExternalStorage =
            "com.bbflight.background_downloader.config.useExternalStorage"
        const val keyConfigSkipExistingFiles =
            "com.bbflight.background_downloader.config.skipExistingFiles"
        const val keyConfigTempFilePath =
            "com.bbflight.background_downloader.config.tempFilePath"
        const val keyConfigHoldingQueueActive =
            "com.bbflight.background_downloader.config.holdingQueueActive"
        const val keyConfigHoldingQueueMaxConcurrent =
            "com.bbflight.background_downloader.config.holdingQueueMaxConcurrent"
        const val keyConfigHoldingQueueMaxConcurrentByHost =
            "com.bbflight.background_downloader.config.holdingQueueMaxConcurrentByHost"
        const val keyConfigHoldingQueueMaxConcurrentByGroup =
            "com.bbflight.background_downloader.config.holdingQueueMaxConcurrentByGroup"


        @SuppressLint("StaticFieldLeak")
        var notificationButtonText =
            Collections.synchronizedMap(mutableMapOf<String, String>()) // for localization
        var firstBackgroundChannel: MethodChannel? = null
        val bgChannelByTaskId = ConcurrentHashMap<String, MethodChannel>()
        var requireWifi = RequireWiFi.asSetByTask // global setting
        // MutableMap, so contains checks keys: ConcurrentHashMap.contains checks values
        val cancelUpdateSentForTaskId: MutableMap<String, Long> =
            ConcurrentHashMap<String, Long>() // <taskId, timeMillis>
        val pausedTaskIds =
            Collections.synchronizedSet(mutableSetOf<String>()) // <taskId>, acts as flag
        val canceledTaskIds =
            Collections.synchronizedSet(mutableSetOf<String>()) // <taskId>, acts as flag
        val parallelDownloadTaskWorkers =
            Collections.synchronizedMap(HashMap<String, ParallelDownloadTaskRunner>())
        val tasksToReEnqueue =
            Collections.synchronizedSet(mutableSetOf<Task>()) // for when WiFi requirement changes
        val slotReleasedRunIds: MutableSet<String> =
            ConcurrentHashMap.newKeySet() // <runId> of canceled runs whose holding queue slot was released
        val startedRunIds: MutableSet<String> =
            ConcurrentHashMap.newKeySet() // <runId> of runs that release their own slot when they end
        val activeUidtJobTaskIds: MutableSet<String> =
            ConcurrentHashMap.newKeySet() // <taskId> of currently running UIDT jobs
        val notificationConfigJsonStrings =
            Collections.synchronizedMap(mutableMapOf<String, String>()) // by taskId
        var forceFailPostOnBackgroundChannel = false
        val remainingBytesToDownload =
            ConcurrentHashMap<String, Long>() // <taskId, size>
        var haveLoggedProxyMessage = false
        @Volatile
        var holdingQueue: HoldingQueue? = null
        private val holdingQueueInitLock = Any()
        @Volatile
        var customSslSocketFactory: javax.net.ssl.SSLSocketFactory? = null
        val isCreatingHeadlessCallbackEngine = java.util.concurrent.atomic.AtomicBoolean(false)
        private val canResumeLock = Any()
        private val taskCanResumeById = HashMap<String, Boolean>()
        private val canResumeWaiters = HashMap<String, MutableList<CompletableDeferred<Boolean>>>()

        internal fun setTaskCanResume(taskId: String, canResume: Boolean) {
            val waiters = synchronized(canResumeLock) {
                taskCanResumeById[taskId] = canResume
                canResumeWaiters.remove(taskId)
            }
            waiters?.forEach { it.complete(canResume) }
        }

        internal fun getTaskCanResume(taskId: String): Boolean? =
            synchronized(canResumeLock) { taskCanResumeById[taskId] }

        internal fun clearTaskCanResume(taskId: String, completeWaitersWith: Boolean) {
            val waiters = synchronized(canResumeLock) {
                taskCanResumeById.remove(taskId)
                canResumeWaiters.remove(taskId)
            }
            waiters?.forEach { it.complete(completeWaitersWith) }
        }

        internal fun removeCachedTaskCanResumeIfFalse(taskId: String) {
            synchronized(canResumeLock) {
                if (taskCanResumeById[taskId] == false && canResumeWaiters[taskId].isNullOrEmpty()) {
                    taskCanResumeById.remove(taskId)
                }
            }
        }

        internal fun registerCanResumeWaiterForTesting(
            taskId: String,
            deferred: CompletableDeferred<Boolean>
        ) {
            synchronized(canResumeLock) {
                val list = canResumeWaiters[taskId]
                if (list != null) {
                    list.add(deferred)
                } else {
                    canResumeWaiters[taskId] = mutableListOf(deferred)
                }
            }
        }

        internal suspend fun awaitTaskCanResume(context: Context, task: Task): Boolean {
            val appContext = context.applicationContext
            val taskId = task.taskId
            val store = NativeStore.getInstance(appContext)
            if (store.hasResumeData(taskId)) {
                return true
            }
            getTaskCanResume(taskId)?.let { return it }
            if (!task.allowPause) {
                return false
            }
            val deferred = CompletableDeferred<Boolean>()
            val existing = synchronized(canResumeLock) {
                taskCanResumeById[taskId]?.let { return@synchronized it }
                val list = canResumeWaiters[taskId]
                if (list != null) {
                    list.add(deferred)
                } else {
                    canResumeWaiters[taskId] = mutableListOf(deferred)
                }
                null
            }
            if (existing != null) {
                return existing
            }
            if (store.hasResumeData(taskId)) {
                synchronized(canResumeLock) {
                    canResumeWaiters[taskId]?.remove(deferred)
                    if (canResumeWaiters[taskId]?.isEmpty() == true) {
                        canResumeWaiters.remove(taskId)
                    }
                }
                return true
            }
            val isHeld = withHoldingQueueLock(appContext) { hq -> hq?.taskForId(taskId) != null }
            val isActive = isHeld ||
                store.hasTask(taskId) ||
                NativeScheduled.hasTask(appContext, taskId) ||
                NativeDependent.hasTask(appContext, taskId) ||
                LogicalTaskManager.hasTask(appContext, taskId) ||
                NotificationReceiver.isTaskActiveOnPlatform(appContext, taskId)
            val shortCircuit: Boolean? = synchronized(canResumeLock) {
                taskCanResumeById[taskId]?.also {
                    canResumeWaiters[taskId]?.remove(deferred)
                    if (canResumeWaiters[taskId]?.isEmpty() == true) {
                        canResumeWaiters.remove(taskId)
                    }
                } ?: if (!deferred.isCompleted && !isActive) {
                    canResumeWaiters[taskId]?.remove(deferred)
                    if (canResumeWaiters[taskId]?.isEmpty() == true) {
                        canResumeWaiters.remove(taskId)
                    }
                    false
                } else {
                    null
                }
            }
            if (shortCircuit != null) {
                return if (shortCircuit) true else store.hasResumeData(taskId)
            }
            return deferred.await()
        }

        internal suspend fun pauseSingleTask(context: Context, taskId: String): Boolean {
            val appContext = context.applicationContext
            return if (NativeDependent.hasTask(appContext, taskId)) {
                NativeDependent.pauseDependent(appContext, taskId)
            } else if (LogicalTaskManager.hasTask(appContext, taskId)) {
                LogicalTaskManager.pause(appContext, taskId)
            } else if (NativeScheduled.hasTask(appContext, taskId)) {
                NativeScheduled.pauseScheduled(appContext, taskId)
            } else if (NativeRetry.hasTask(appContext, taskId)) {
                false
            } else {
                ensureHoldingQueue(appContext)?.pauseTaskWithId(taskId)
                    ?: pauseTaskWithId(taskId)
            }
        }

        internal suspend fun enqueueChunkTask(
            context: Context,
            chunkTask: Task,
            resumeData: ResumeData?
        ): Boolean {
            val appContext = context.applicationContext
            pausedTaskIds.remove(chunkTask.taskId)
            val hq = ensureHoldingQueue(appContext)
            return if (hq == null) {
                doEnqueue(appContext, chunkTask, null, resumeData)
            } else {
                val nativeStore = NativeStore.getInstance(appContext)
                clearTaskCanResume(chunkTask.taskId, completeWaitersWith = false)
                nativeStore.deletePausedTask(chunkTask.taskId)
                nativeStore.deleteResumeData(chunkTask.taskId)
                hq.add(
                    EnqueueItem(
                        context = appContext,
                        task = chunkTask,
                        notificationConfigJsonString = null,
                        resumeData = resumeData
                    ),
                    beforeAdvance = {
                        processStatusUpdate(
                            chunkTask,
                            TaskStatus.enqueued,
                            PreferenceManager.getDefaultSharedPreferences(appContext),
                            context = appContext
                        )
                    }
                )
                true
            }
        }

        internal fun deleteTempFilesForResumeData(
            context: Context,
            task: Task,
            resumeData: ResumeData?
        ) {
            if (resumeData == null) return
            if (task.isParallelDownloadTask() && resumeData.data.isNotEmpty()) {
                val chunks = runCatching {
                    bdJson.decodeFromString<List<Chunk>>(resumeData.data)
                }.getOrNull() ?: return
                val store = NativeStore.getInstance(context)
                for (chunk in chunks) {
                    val chunkResume = store.getResumeData(chunk.task.taskId)
                    if (chunkResume != null && chunkResume.data.isNotEmpty()) {
                        runCatching { File(chunkResume.data).delete() }
                    }
                    store.deleteResumeData(chunk.task.taskId)
                    runCatching { File(chunk.task.filePath(context)).delete() }
                }
            } else if (task.isDownloadTask() && resumeData.data.isNotEmpty()) {
                runCatching { File(resumeData.data).delete() }
            }
        }

        fun ensureHoldingQueue(context: Context): HoldingQueue? {
            holdingQueue?.let { return it }
            val appContext = context.applicationContext
            val prefs = PreferenceManager.getDefaultSharedPreferences(appContext)
            if (!prefs.getBoolean(keyConfigHoldingQueueActive, false)) {
                return null
            }
            return synchronized(holdingQueueInitLock) {
                holdingQueue?.let { return@synchronized it }
                if (!prefs.getBoolean(keyConfigHoldingQueueActive, false)) {
                    return@synchronized null
                }
                val hq = HoldingQueue(appContext, WorkManager.getInstance(appContext)).apply {
                    maxConcurrent = prefs.getInt(keyConfigHoldingQueueMaxConcurrent, 1 shl 20)
                    maxConcurrentByHost =
                        prefs.getInt(keyConfigHoldingQueueMaxConcurrentByHost, 1 shl 20)
                    maxConcurrentByGroup =
                        prefs.getInt(keyConfigHoldingQueueMaxConcurrentByGroup, 1 shl 20)
                }
                holdingQueue = hq
                hq
            }
        }

        private suspend inline fun <T> withHoldingQueueLock(
            context: Context,
            block: (HoldingQueue?) -> T
        ): T {
            val hq = ensureHoldingQueue(context)
            return if (hq != null) {
                hq.stateMutex.withLock { block(hq) }
            } else {
                block(null)
            }
        }

        internal fun shouldUseUidtJobScheduler(
            taskPriority: Int,
            hasRunningNotification: Boolean,
            sdkInt: Int,
            hasRunUserInitiatedJobsPermission: Boolean,
            canRunUserInitiatedJobs: Boolean
        ): Boolean =
            taskPriority == 0 &&
                hasRunningNotification &&
                sdkInt >= 34 &&
                hasRunUserInitiatedJobsPermission &&
                canRunUserInitiatedJobs

        /**
         * Enqueue a WorkManager task based on the provided parameters
         */
        suspend fun doEnqueue(
            context: Context,
            task: Task,
            notificationConfigJsonString: String?,
            resumeData: ResumeData?,
            initialDelayMillis: Long = 0,
            plugin: BDPlugin? = null,
            skipEnqueuedStatusUpdate: Boolean = false
        ): Boolean {
            val expedited = task.priority < 5 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
            val actualDelayMillis = if (initialDelayMillis > 0 && expedited) {
                kotlinx.coroutines.delay(initialDelayMillis)
                0L
            } else {
                initialDelayMillis
            }

            Log.i(TAG, "Enqueuing task with id ${task.taskId}")
            QueueService.markTaskActive(task.taskId)
            // store backgroundChannel to be used by this task
            val bgChannel = backgroundChannel(plugin)
            if (bgChannel != null) {
                bgChannelByTaskId[task.taskId] = bgChannel
            } else {
                Log.w(TAG, "Could not find backgroundChannel for taskId ${task.taskId}")
            }
            holdingQueue?.hostByTaskId?.set(
                task.taskId,
                task.host()
            ) // store host if we have a HoldingQueue
            canceledTaskIds.remove(task.taskId) // reset flag
            cancelUpdateSentForTaskId.remove(task.taskId) // reset flag
            
            val prefs = PreferenceManager.getDefaultSharedPreferences(context)
            val runInForegroundFileSize = prefs.getInt(keyConfigForegroundFileSize, -1)
            if (prefs.contains(keyRequireWiFi)) {
                val ordinal = prefs.getInt(keyRequireWiFi, 0)
                if (ordinal in RequireWiFi.entries.indices) {
                    requireWifi = RequireWiFi.entries[ordinal]
                }
            }
            if (notificationConfigJsonString != null) {
                notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
            }
            // UIDT (JobScheduler) is used only if task priority is 0 (max priority),
            // notificationConfig has a running notification (required for foreground),
            // API level is >= 34 (Upside Down Cake), and UIDT permission/AppOp allow it
            val hasRunningNotification = if (notificationConfigJsonString != null) {
                try {
                    bdJson.decodeFromString<NotificationConfig>(notificationConfigJsonString).running != null
                } catch (_: Exception) {
                    false
                }
            } else {
                false
            }
            val hasUidtPermission = if (Build.VERSION.SDK_INT >= 34) {
                ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.RUN_USER_INITIATED_JOBS
                ) == PackageManager.PERMISSION_GRANTED
            } else {
                false
            }
            val jobScheduler = if (Build.VERSION.SDK_INT >= 34) {
                context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
            } else {
                null
            }
            val canRunUidt = if (Build.VERSION.SDK_INT >= 34 && jobScheduler != null) {
                try {
                    jobScheduler.canRunUserInitiatedJobs()
                } catch (_: Exception) {
                    true
                }
            } else {
                false
            }
            var useJobScheduler = shouldUseUidtJobScheduler(
                taskPriority = task.priority,
                hasRunningNotification = hasRunningNotification,
                sdkInt = Build.VERSION.SDK_INT,
                hasRunUserInitiatedJobsPermission = hasUidtPermission,
                canRunUserInitiatedJobs = canRunUidt
            )
            if (task.priority == 0 && hasRunningNotification && Build.VERSION.SDK_INT >= 34 && !useJobScheduler) {
                if (!hasUidtPermission) {
                    Log.w(TAG, "RUN_USER_INITIATED_JOBS permission not granted, falling back to WorkManager for task ${task.taskId}")
                } else if (!canRunUidt) {
                    Log.w(TAG, "App cannot run user-initiated jobs, falling back to WorkManager for task ${task.taskId}")
                }
            }

            val taskRequiresWifi = taskRequiresWifi(task)
            // Persist Task before scheduling so workers/UIDT/reset can always find it,
            // and clear stale pause resume data before starting the new/resumed run
            val nativeStore = NativeStore.getInstance(context)
            clearTaskCanResume(task.taskId, completeWaitersWith = false)
            val wasPaused = nativeStore.deletePausedTask(task.taskId)
            nativeStore.putTask(task)
            nativeStore.deleteResumeData(task.taskId)

            var success = false
            if (useJobScheduler) {
                try {
                    val scheduler = jobScheduler
                        ?: (context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler)
                    val componentName = ComponentName(context, UIDTJobService::class.java)
                    val extras = PersistableBundle().apply {
                        putString(TaskWorker.keyTask, taskToJsonString(task))
                        if (notificationConfigJsonString != null) {
                            putString(TaskWorker.keyNotificationConfig, notificationConfigJsonString)
                        }
                        if (resumeData != null) {
                            putString(TaskWorker.keyResumeDataData, resumeData.data)
                            putLong(TaskWorker.keyStartByte, resumeData.requiredStartByte)
                            putString(TaskWorker.keyETag, resumeData.eTag)
                        }
                    }
                    
                    val jobInfoBuilder = JobInfo.Builder(task.taskId.hashCode(), componentName)
                        .setRequiresCharging(false)
                        .setExtras(extras)

                    if (taskRequiresWifi) {
                        if (Build.VERSION.SDK_INT >= 28) {
                            jobInfoBuilder.setRequiredNetwork(wifiNetworkRequest())
                        } else {
                            jobInfoBuilder.setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                        }
                    } else {
                        jobInfoBuilder.setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                    }
                    
                    if (Build.VERSION.SDK_INT >= 34) {
                        jobInfoBuilder.setUserInitiated(true)
                        // Provide a default estimate if actual size is unknown to help OS scheduling
                        jobInfoBuilder.setEstimatedNetworkBytes(1024L * 1024L * 10L, JobInfo.NETWORK_BYTES_UNKNOWN.toLong())
                    }

                    if (actualDelayMillis > 0L && Build.VERSION.SDK_INT < 34) {
                        jobInfoBuilder.setMinimumLatency(actualDelayMillis)
                    }
                    
                    val result = scheduler.schedule(jobInfoBuilder.build())
                    success = (result == JobScheduler.RESULT_SUCCESS)
                    if (!success) {
                        Log.w(TAG, "Unable to schedule JobScheduler job for taskId ${task.taskId}, falling back to WorkManager")
                        useJobScheduler = false
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "Exception scheduling JobScheduler job for taskId ${task.taskId}, falling back to WorkManager", e)
                    useJobScheduler = false
                }
            }
            if (!useJobScheduler) {
                // Use WorkManager
                val dataBuilder = Data.Builder().putString(TaskWorker.keyTask, taskToJsonString(task))
                if (notificationConfigJsonString != null) {
                    dataBuilder.putString(
                        TaskWorker.keyNotificationConfig,
                        notificationConfigJsonString
                    )
                    notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
                }
                if (resumeData != null) {
                    dataBuilder.putString(TaskWorker.keyResumeDataData, resumeData.data)
                        .putLong(TaskWorker.keyStartByte, resumeData.requiredStartByte)
                        .putString(TaskWorker.keyETag, resumeData.eTag)
                }
                val data = dataBuilder.build()
                
                val constraints = Constraints.Builder().apply {
                    if (taskRequiresWifi) {
                        if (Build.VERSION.SDK_INT >= 28) {
                            setRequiredNetworkRequest(wifiNetworkRequest(), NetworkType.UNMETERED)
                        } else {
                            setRequiredNetworkType(NetworkType.UNMETERED)
                        }
                    } else {
                        setRequiredNetworkType(NetworkType.CONNECTED)
                    }
                }.build()
                val requestBuilder: OneTimeWorkRequest.Builder? =
                    createRequestBuilder(task, data, constraints)
                if (requestBuilder != null) {
                    if (actualDelayMillis != 0L) {
                        requestBuilder.setInitialDelay(actualDelayMillis, TimeUnit.MILLISECONDS)
                    }

                    if (expedited) {
                        requestBuilder.setExpedited(policy = OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                    }
                    val workManager = WorkManager.getInstance(context)
                    success = try {
                        val operation = try {
                            workManager.enqueue(requestBuilder.build())
                        } catch (e: Exception) {
                            if (expedited) {
                                Log.i(TAG, "Could not enqueue expedited task, falling back to non-expedited")
                                val nonExpeditedRequestBuilder =
                                    createRequestBuilder(task, data, constraints) ?: throw e
                                if (actualDelayMillis != 0L) {
                                    nonExpeditedRequestBuilder.setInitialDelay(
                                        actualDelayMillis,
                                        TimeUnit.MILLISECONDS
                                    )
                                }
                                workManager.enqueue(nonExpeditedRequestBuilder.build())
                            } else {
                                throw e
                            }
                        }
                        operation.result.get()
                        true
                    } catch (_: Throwable) {
                        Log.w(
                            TAG,
                            "Unable to start background request for taskId ${task.taskId}"
                        )
                        false
                    }
                }
            }

            if (success) {
                if (initialDelayMillis != 0L) {
                    delay(min(100L, initialDelayMillis))
                }
                if (!skipEnqueuedStatusUpdate &&
                    holdingQueue?.enqueuedTaskIds?.contains(task.taskId) != true
                ) {
                    processStatusUpdate(task, TaskStatus.enqueued, prefs, context = context)
                }

                // Register the enqueue with the NotificationService
                if (!skipEnqueuedStatusUpdate) {
                    NotificationService.registerEnqueue(
                        EnqueueItem(
                            context = context,
                            task = task,
                            notificationConfigJsonString = notificationConfigJsonString
                        ), success = true
                    )
                }
                return true
            }
            nativeStore.deleteTask(task.taskId)
            if (resumeData != null) {
                nativeStore.putResumeData(resumeData)
            }
            if (wasPaused) {
                nativeStore.putPausedTask(task)
            }
            return false
        }

        /** True if task requires WiFi, based on global and task-specific settings */
        fun taskRequiresWifi(task: Task): Boolean {
            return (requireWifi == RequireWiFi.forAllTasks || (requireWifi == RequireWiFi.asSetByTask && task.requiresWiFi))
        }

        /**
         * Create a NetworkRequest requiring Wi-Fi and internet capability
         *
         * [NetworkRequest.Builder] requires NET_CAPABILITY_NOT_VPN by default, which would
         * block the task whenever a VPN is active. A VPN network reports the transport of its
         * underlying network, so VPNs running over Wi-Fi are allowed while VPNs over cellular
         * still do not satisfy the request
         */
        internal fun wifiNetworkRequest(): NetworkRequest =
            NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build()

        /**
         * Create a [OneTimeWorkRequestBuilder] for the given [task], [data] and [constraints]
         *
         * Returns the builder, or null if the task type is unknown
         */
        private fun createRequestBuilder(
            task: Task,
            data: Data,
            constraints: Constraints
        ): OneTimeWorkRequest.Builder? {
            val requestBuilder = when (task.taskType) {
                "ParallelDownloadTask" -> OneTimeWorkRequestBuilder<ParallelDownloadTaskWorker>()
                "DownloadTask" -> OneTimeWorkRequestBuilder<DownloadTaskWorker>()
                "UriDownloadTask" -> OneTimeWorkRequestBuilder<DownloadTaskWorker>()
                "UploadTask" -> OneTimeWorkRequestBuilder<UploadTaskWorker>()
                "UriUploadTask" -> OneTimeWorkRequestBuilder<UploadTaskWorker>()
                "MultiUploadTask" -> OneTimeWorkRequestBuilder<UploadTaskWorker>()
                "DataTask" -> OneTimeWorkRequestBuilder<DataTaskWorker>()
                else -> {
                    Log.w(TAG, "Unknown taskType: ${task.taskType}")
                    return null
                }
            }
            requestBuilder.setInputData(data)
                .setConstraints(constraints).addTag(TAG).addTag("taskId=${task.taskId}")
                .addTag("group=${task.group}")
            return requestBuilder
        }

        /** cancel tasks with [taskIds] and return true if successful */
        suspend fun cancelTasksWithIds(context: Context, taskIds: Iterable<String>): Boolean {
            val logicalIds = mutableListOf<String>()
            val regularIds = mutableListOf<String>()
            for (taskId in taskIds) {
                if (NativeDependent.cancelDependent(context, taskId, emitCanceled = true)) {
                    continue
                }
                if (LogicalTaskManager.hasTask(context, taskId)) {
                    logicalIds.add(taskId)
                } else {
                    regularIds.add(taskId)
                }
            }
            var success = true
            for (logicalId in logicalIds) {
                success = success && LogicalTaskManager.cancel(context, logicalId)
            }
            if (regularIds.isEmpty()) {
                return success
            }
            val regularIdsToCancel = mutableListOf<String>()
            for (taskId in regularIds) {
                if (NativeScheduled.cancelScheduled(context, taskId, emitCanceled = true)) {
                    continue
                }
                if (!NativeRetry.cancelRetry(context, taskId, emitCanceled = true)) {
                    regularIdsToCancel.add(taskId)
                }
            }
            if (regularIdsToCancel.isEmpty()) {
                return success
            }
            val workManager = WorkManager.getInstance(context)
            Log.v(TAG, "Canceling taskIds $regularIdsToCancel")
            val regularSuccess = withHoldingQueueLock(context) { hq ->
                val taskIdsRemovedFromHoldingQueue =
                    hq?.cancelTasksWithIds(context, regularIdsToCancel) ?: listOf()
                val taskIdsRemaining = regularIdsToCancel.filter { !taskIdsRemovedFromHoldingQueue.contains(it) }
                var innerSuccess = true
                for (taskId in taskIdsRemaining) {
                    val pausedTask = NativeStore.getInstance(context).getPausedTask(taskId)
                    if (pausedTask != null) {
                        cancelInactiveTask(context, pausedTask)
                        val notificationGroup =
                            NotificationService.groupNotificationWithTaskId(pausedTask.taskId)
                        with(NotificationManagerCompat.from(context)) {
                            if (notificationGroup == null) {
                                cancel(pausedTask.taskId.hashCode())
                            } else {
                                NotificationService.createUpdateNotificationWorker(
                                    context,
                                    bdJson.encodeToString(pausedTask),
                                    bdJson.encodeToString(notificationGroup.notificationConfig),
                                    TaskStatus.canceled.ordinal
                                )
                            }
                        }
                    } else {
                        innerSuccess = innerSuccess && cancelActiveTaskWithId(context, taskId, workManager)
                    }
                }
                innerSuccess
            }
            return success && regularSuccess
        }

        /**
         * Cancel task with [taskId] and return true if successful
         *
         * The [taskId] must be managed by the [workManager]
         */
        suspend fun cancelActiveTaskWithId(
            context: Context, taskId: String, workManager: WorkManager
        ): Boolean {
            if (LogicalTaskManager.hasTask(context, taskId)) {
                return LogicalTaskManager.cancel(context, taskId)
            }
            // cancel chunk tasks if this is a ParallelDownloadTask
            parallelDownloadTaskWorkers[taskId]?.cancelAllChunkTasks()

            var jobCanceled = false
            if (Build.VERSION.SDK_INT >= 34) {
                val jobScheduler =
                    context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                jobScheduler.getPendingJob(taskId.hashCode())?.let { jobInfo ->
                    val taskJson = jobInfo.extras.getString(TaskWorker.keyTask)
                    if (taskJson != null) {
                        try {
                            val task = bdJson.decodeFromString<Task>(taskJson)
                            if (task.taskId == taskId) {
                                canceledTaskIds.add(taskId)
                                val prefs = PreferenceManager.getDefaultSharedPreferences(context)
                                processStatusUpdate(
                                    task,
                                    TaskStatus.canceled,
                                    prefs,
                                    context = context
                                )
                                ensureHoldingQueue(context)?.taskFinished(task)
                                // remove outstanding notification for task or group
                                val notificationGroup =
                                    NotificationService.groupNotificationWithTaskId(taskId)
                                with(NotificationManagerCompat.from(context)) {
                                    if (notificationGroup == null) {
                                        cancel(task.taskId.hashCode())
                                    } else {
                                        // update notification for group
                                        NotificationService.createUpdateNotificationWorker(
                                            context,
                                            bdJson.encodeToString(task),
                                            bdJson.encodeToString(notificationGroup.notificationConfig),
                                            TaskStatus.canceled.ordinal
                                        )
                                    }
                                }
                                jobScheduler.cancel(jobInfo.id)
                                jobCanceled = true
                            }
                        } catch (e: Exception) {
                            Log.e(TAG, "Error decoding task from JobScheduler: $e")
                        }
                    }
                }
            }

            // get the workInfos for the task (should be only one)
            val workInfos = withContext(Dispatchers.IO) {
                workManager.getWorkInfosByTag("taskId=$taskId").get()
            }
            if (workInfos.isEmpty()) {
                if (jobCanceled) return true
                Log.d(TAG, "Could not find tasks to cancel")
                return false
            }
            // send cancel update and remove notification
            val prefs = PreferenceManager.getDefaultSharedPreferences(context)
            val task = NativeStore.getInstance(context).getTask(taskId)
            for (workInfo in workInfos) {
                // skip WorkInfos of earlier runs, whose slot was already released
                if (!workInfo.state.isFinished) {
                    // send cancellation update for tasks that have not yet finished
                    // and remove associated notification
                    if (task != null) {
                        canceledTaskIds.add(task.taskId)
                        val releaseSlot = releaseSlotAtCancel(workInfo.id.toString())
                        processStatusUpdate(
                            task,
                            TaskStatus.canceled,
                            prefs,
                            context = context
                        )
                        if (releaseSlot) {
                            ensureHoldingQueue(context)?.taskFinished(task)
                        }
                        // remove outstanding notification for task or group
                        val notificationGroup =
                            NotificationService.groupNotificationWithTaskId(taskId)
                        with(NotificationManagerCompat.from(context)) {
                            if (notificationGroup == null) {
                                cancel(task.taskId.hashCode())
                            } else {
                                // update notification for group
                                NotificationService.createUpdateNotificationWorker(
                                    context,
                                    bdJson.encodeToString(task),
                                    bdJson.encodeToString(notificationGroup.notificationConfig),
                                    TaskStatus.canceled.ordinal
                                )
                            }
                        }
                    } else {
                        Log.d(TAG, "Could not find task with taskId $taskId to cancel")
                    }
                }
                val operation = workManager.cancelAllWorkByTag("taskId=$taskId")
                try {
                    withContext(Dispatchers.IO) {
                        operation.result.get()
                    }
                } catch (_: Throwable) {
                    Log.w(TAG, "Unable to cancel taskId $taskId in operation: $operation")
                    return false
                }
            }
            return true
        }

        /**
         * Returns true if the holding queue slot of the canceled WorkManager run [runId] must be
         * released now, because the run hasn't started. A run that has started releases its slot
         * when it ends, so its transfer counts towards maxConcurrent until it stops
         */
        fun releaseSlotAtCancel(runId: String): Boolean {
            if (startedRunIds.contains(runId)) {
                return false
            }
            // the run can still start and finish, and must not then release the slot again,
            // which a re-enqueued task may hold by then
            slotReleasedRunIds.add(runId)
            return true
        }

        /**
         * Cancel [task] that is not active
         *
         * Because this [task] is not managed by a [WorkManager] it is cancelled directly. This
         * is normally called from a notification when the task is paused (which is why it is
         * inactive), and therefore the caller must remove the notification that triggered the
         * cancellation. See [NotificationReceiver]
         */
        suspend fun cancelInactiveTask(
            context: Context,
            task: Task,
            notificationConfigJsonString: String? = null
        ) {
            Log.d(TAG, "Canceling inactive task")
            val prefs = PreferenceManager.getDefaultSharedPreferences(context)
            val nativeStore = NativeStore.getInstance(context)
            val storedResume = nativeStore.getResumeData(task.taskId)
            deleteTempFilesForResumeData(context, task, storedResume)
            val effectiveNotificationConfig =
                notificationConfigJsonString ?: notificationConfigJsonStrings[task.taskId]
            if (effectiveNotificationConfig != null) {
                // update the notification via an UpdateNotificationWorker
                NotificationService.createUpdateNotificationWorker(
                    context,
                    bdJson.encodeToString(task),
                    effectiveNotificationConfig,
                    TaskStatus.canceled.ordinal
                )
            }
            processStatusUpdate(task, TaskStatus.canceled, prefs, context = context)
        }

        /**
         * Pause the task with this [taskId]
         *
         * Marks the task for pausing, actual pausing happens in [TaskWorker]
         */
        @Suppress("SameReturnValue")
        fun pauseTaskWithId(taskId: String): Boolean {
            pausedTaskIds.add(taskId)
            return true
        }

        /**
         * Return the backgroundChannel for the given [plugin] or [taskId]
         *
         * If no channel can be found, returns null
         *
         * Will attempt to match on [plugin] first
         */
        fun backgroundChannel(
            plugin: BDPlugin? = null,
            taskId: String = "bgd_non_existent_id"
        ): MethodChannel? {
            return plugin?.backgroundChannel ?: bgChannelByTaskId[taskId] ?: firstBackgroundChannel
        }
    }

    private var channel: MethodChannel? = null
    private var backgroundChannel: MethodChannel? = null
    private var isHeadlessCallbackPlugin = false
    private lateinit var applicationContext: Context
    private lateinit var mainScope: CoroutineScope
    private lateinit var defaultScope: CoroutineScope
    private var binaryMessenger: BinaryMessenger? = null
    private var uriUtilsChannel: MethodChannel? = null
    private var activityBinding: ActivityPluginBinding? = null
    private val newIntentListener = PluginRegistry.NewIntentListener { intent ->
        handleIntent(intent)
    }
    var activity: Activity? = null


    /**
     * Attaches the plugin to the Flutter engine and performs initialization
     */
    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        if (isCreatingHeadlessCallbackEngine.get()) {
            isHeadlessCallbackPlugin = true
            return
        }
        applicationContext = flutterPluginBinding.applicationContext
        mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        defaultScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        binaryMessenger = flutterPluginBinding.binaryMessenger
        backgroundChannel =
            MethodChannel(
                flutterPluginBinding.binaryMessenger,
                "com.bbflight.background_downloader.background"
            )
        if (firstBackgroundChannel == null) {
            firstBackgroundChannel = backgroundChannel
        }
        channel = MethodChannel(
            flutterPluginBinding.binaryMessenger, "com.bbflight.background_downloader"
        )
        channel?.setMethodCallHandler(this)
        uriUtilsChannel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            "com.bbflight.background_downloader.uriutils"
        ).also {
            it.setMethodCallHandler(UriUtilsMethodCallHelper(this))
        }
        val prefs = PreferenceManager.getDefaultSharedPreferences(applicationContext)
        requireWifi = RequireWiFi.entries[prefs.getInt(keyRequireWiFi, 0)]
        // Clear expired items on a background dispatcher to avoid blocking the main thread
        defaultScope.launch {
            NotificationTapStore.prune(applicationContext)
            ensureHoldingQueue(applicationContext)
            val workManager = WorkManager.getInstance(applicationContext)
            val allWorkInfos = withContext(Dispatchers.IO) {
                workManager.getWorkInfosByTag(TAG).get()
            }
            val hasPendingJobs = if (Build.VERSION.SDK_INT >= 34) {
                val jobScheduler =
                    applicationContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                jobScheduler.allPendingJobs.isNotEmpty()
            } else {
                false
            }
            if (allWorkInfos.isEmpty() && !hasPendingJobs) {
                NativeStore.getInstance(applicationContext).clearTasks()
            }
        }
    }


    /**
     * Free up resources.
     *
     * BinaryMessenger and Plugin references are set to null and removed.
     * BackgroundChannel is set to null, and references to it removed if it no longer in use anywhere
     * */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        if (isHeadlessCallbackPlugin) {
            return
        }
        mainScope.cancel()
        defaultScope.cancel()
        channel?.setMethodCallHandler(null)
        channel = null
        uriUtilsChannel?.setMethodCallHandler(null)
        uriUtilsChannel = null
        val detachedChannel = backgroundChannel
        if (detachedChannel != null) {
            bgChannelByTaskId.entries.removeAll { it.value == detachedChannel }
            if (firstBackgroundChannel == detachedChannel) {
                firstBackgroundChannel = null
            }
        }
        backgroundChannel = null
        binaryMessenger = null
    }

    /** Processes the methodCall coming from Dart */
    override fun onMethodCall(call: MethodCall, result: Result) {
        mainScope.launch {
            try {
                val res: Any? = when (call.method) {
                    "enqueue" -> methodEnqueue(call)
                    "enqueueAll" -> methodEnqueueAll(call)
                    "resume" -> methodResume(call)
                    "taskCanResume" -> methodTaskCanResume(call)
                    "pausedTasks" -> methodPausedTasks(call)
                    "getResumeData" -> methodGetResumeData(call)
                    "setResumeData" -> methodSetResumeData(call)
                    "removeResumeData" -> methodRemoveResumeData(call)
                    "reset" -> methodReset(call)
                    "allTasks" -> methodAllTasks(call)
                    "cancelTasksWithIds" -> methodCancelTasksWithIds(call)
                    "killTaskWithId" -> methodKillTaskWithId(call)
                    "taskForId" -> methodTaskForId(call)
                    "pause" -> methodPause(call)
                    "pauseAll" -> methodPauseAll(call)
                    "updateNotification" -> methodUpdateNotification(call)
                    "moveToSharedStorage" -> methodMoveToSharedStorage(call)
                    "pathInSharedStorage" -> methodPathInSharedStorage(call)
                    "openFile" -> methodOpenFile(call)
                    "requireWiFi" -> methodRequireWiFi(call)
                    "getRequireWiFiSetting" -> methodGetRequireWiFiSetting()
                    // ParallelDownloadTask child updates
                    "chunkStatusUpdate" -> methodUpdateChunkStatus(call)
                    "chunkProgressUpdate" -> methodUpdateChunkProgress(call)
                    // Permissions
                    "permissionStatus" -> methodPermissionStatus(call)
                    "requestPermission" -> methodRequestPermission(call)
                    "shouldShowPermissionRationale" -> methodShouldShowPermissionRationale(call)
                    // internal use
                    "popResumeData" -> methodPopResumeData()
                    "popStatusUpdates" -> methodPopStatusUpdates()
                    "popProgressUpdates" -> methodPopProgressUpdates()
                    "getTaskTimeout" -> methodGetTaskTimeout()
                    "registerCallbackDispatcher" -> methodRegisterCallbackDispatcher(call)
                    "registerLogicalTaskHandler" -> methodRegisterLogicalTaskHandler(call)
                    "unregisterLogicalTaskHandler" -> methodUnregisterLogicalTaskHandler(call)
                    "resumeLogicalTask" -> methodResumeLogicalTask(call)
                    // configuration
                    "configForegroundFileSize" -> methodConfigForegroundFileSize(call)
                    "configProxyAddress" -> methodConfigProxyAddress(call)
                    "configProxyPort" -> methodConfigProxyPort(call)
                    "configRequestTimeout" -> methodConfigRequestTimeout(call)
                    "configBypassTLSCertificateValidation" -> methodConfigBypassTLSCertificateValidation()
                    "configCheckAvailableSpace" -> methodConfigCheckAvailableSpace(call)
                    "configUseCacheDir" -> methodConfigUseCacheDir(call)
                    "configUseExternalStorage" -> methodConfigUseExternalStorage(call)
                    "configHoldingQueue" -> methodConfigHoldingQueue(call)
                    "configSkipExistingFiles" -> methodConfigSkipExistingFiles(call)
                    "configTempFilePath" -> methodConfigTempFilePath(call)
                    "platformVersion" -> methodPlatformVersion()
                    "forceFailPostOnBackgroundChannel" -> methodForceFailPostOnBackgroundChannel(
                        call
                    )

                    "testSuggestedFilename" -> methodTestSuggestedFilename(call)

                    else -> throw MethodCallException(
                        "notImplemented",
                        "Method ${call.method} not implemented",
                        null
                    )
                }
                result.success(res)
            } catch (e: MethodCallException) {
                result.error(e.errorCode, e.errorMessage, e.errorDetails)
            }
        }
    }


    /**
     * Starts one task, passed as map of values representing a [Task]
     *
     * Returns true if successful, and will emit a status update that the task is running.
     */
    private suspend fun methodEnqueue(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            // Arguments are a list of Task, NotificationConfig?, optionally followed
            // by tempFilePath, startByte and eTag if this enqueue is a resume from pause
            val args = call.arguments as List<*>
            val taskJsonMapString = args[0] as String
            val task = bdJson.decodeFromString<Task>(taskJsonMapString)
            val notificationConfigJsonString = args[1] as String?
            val isResume = args.size == 5
            val resumeData: ResumeData? = if (isResume) {
                val tempFilePath = args[2] as String
                if (tempFilePath.isEmpty()) {
                    null
                } else {
                    val startByte = if (args[3] is Long) args[3] as Long else (args[3] as Int).toLong()
                    val eTag = args[4] as String?
                    ResumeData(task, tempFilePath, startByte, eTag)
                }
            } else {
                null
            }
            enqueueValidatedTask(
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                resumeData = resumeData,
                isResume = isResume
            )
        }

    /**
     * Resumes a paused or failed resumable [Task] using natively persisted [ResumeData]
     * (or [LogicalTaskManager] state).
     */
    private suspend fun methodResume(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as List<*>
            val taskJsonMapString = args[0] as String
            val notificationConfigJsonString = args.getOrNull(1) as String?
            val task = bdJson.decodeFromString<Task>(taskJsonMapString)
            pausedTaskIds.remove(task.taskId)
            val nativeStore = NativeStore.getInstance(applicationContext)
            if (task.isLogicalTask() || LogicalTaskManager.hasTask(applicationContext, task.taskId)) {
                nativeStore.deletePausedTask(task.taskId)
                nativeStore.deleteResumeData(task.taskId)
                return@withContext LogicalTaskManager.resume(
                    applicationContext,
                    task,
                    notificationConfigJsonString,
                    plugin = this@BDPlugin
                )
            }
            val storedResumeData = nativeStore.getResumeData(task.taskId) ?: return@withContext false
            val updatedResumeData = storedResumeData.copy(task = task)
            enqueueValidatedTask(
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                resumeData = updatedResumeData,
                isResume = true
            )
        }

    private suspend fun enqueueValidatedTask(
        task: Task,
        notificationConfigJsonString: String?,
        resumeData: ResumeData?,
        isResume: Boolean
    ): Boolean {
        pausedTaskIds.remove(task.taskId) // reset flag from an earlier pause
        if (!isResume && task.isLogicalTask()) {
            NativeScheduled.cancelScheduled(applicationContext, task.taskId, emitCanceled = false)
            NativeDependent.cancelDependent(applicationContext, task.taskId, emitCanceled = false)
            when (val decision = NativeDependent.evaluateDependencies(applicationContext, task)) {
                EnqueueDependencyDecision.Discard -> return false
                is EnqueueDependencyDecision.Wait -> return NativeDependent.enqueueDependent(
                    applicationContext,
                    task,
                    notificationConfigJsonString,
                    decision.remainingIds,
                    initialMatchedAny = decision.matchedAny,
                    plugin = this@BDPlugin
                )
                EnqueueDependencyDecision.StartImmediately -> {}
            }
            if (NativeScheduled.computeDelayMillis(task) != null) {
                return NativeScheduled.schedule(
                    applicationContext,
                    task,
                    notificationConfigJsonString,
                    PreferenceManager.getDefaultSharedPreferences(applicationContext),
                    plugin = this@BDPlugin
                )
            }
            return LogicalTaskManager.enqueue(
                applicationContext,
                task,
                notificationConfigJsonString,
                plugin = this@BDPlugin
            )
        }
        // validate the task.url and any ParallelDownloadTask urls
        try {
            if (!isValidHttpUrl(task.url) || !task.urls.all { isValidHttpUrl(it) }) {
                Log.i(TAG, "Invalid or unsupported URL scheme for taskId ${task.taskId}")
                return false
            }
            URLDecoder.decode(task.url, "UTF-8")
            for (chunkUrl in task.urls) {
                URLDecoder.decode(chunkUrl, "UTF-8")
            }
        } catch (_: MalformedURLException) {
            Log.i(TAG, "MalformedURLException for taskId ${task.taskId}")
            return false
        } catch (_: IllegalArgumentException) {
            Log.i(TAG, "Could not url-decode url for taskId ${task.taskId}")
            return false
        }
        NativeRetry.cancelRetry(applicationContext, task.taskId, emitCanceled = false)
        NativeScheduled.cancelScheduled(applicationContext, task.taskId, emitCanceled = false)
        NativeDependent.cancelDependent(applicationContext, task.taskId, emitCanceled = false)
        if (!isResume) {
            when (val decision = NativeDependent.evaluateDependencies(applicationContext, task)) {
                EnqueueDependencyDecision.Discard -> return false
                is EnqueueDependencyDecision.Wait -> return NativeDependent.enqueueDependent(
                    applicationContext,
                    task,
                    notificationConfigJsonString,
                    decision.remainingIds,
                    initialMatchedAny = decision.matchedAny,
                    plugin = this@BDPlugin
                )
                EnqueueDependencyDecision.StartImmediately -> {}
            }
        }
        if (!isResume && NativeScheduled.computeDelayMillis(task) != null) {
            return NativeScheduled.schedule(
                applicationContext,
                task,
                notificationConfigJsonString,
                PreferenceManager.getDefaultSharedPreferences(applicationContext),
                plugin = this@BDPlugin
            )
        }
        // enqueue or add to HoldingQueue
        val hq = ensureHoldingQueue(applicationContext)
        return if (hq == null) {
            doEnqueue(
                applicationContext,
                task,
                notificationConfigJsonString,
                resumeData,
                plugin = this@BDPlugin
            )
        } else {
            Log.i(TAG, "Enqueueing task with id ${task.taskId} to the HoldingQueue")
            val nativeStore = NativeStore.getInstance(applicationContext)
            clearTaskCanResume(task.taskId, completeWaitersWith = false)
            nativeStore.deletePausedTask(task.taskId)
            nativeStore.deleteResumeData(task.taskId)
            hq.add(
                EnqueueItem(
                    context = applicationContext,
                    task = task,
                    notificationConfigJsonString = notificationConfigJsonString,
                    resumeData = resumeData,
                    plugin = this@BDPlugin
                ),
                beforeAdvance = {
                    processStatusUpdate(
                        task,
                        TaskStatus.enqueued,
                        PreferenceManager.getDefaultSharedPreferences(applicationContext),
                        context = applicationContext
                    )
                }
            )
            true
        }
    }

    private suspend fun methodTaskCanResume(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val taskJsonString = call.arguments as String
            val task = bdJson.decodeFromString<Task>(taskJsonString)
            awaitTaskCanResume(applicationContext, task)
        }

    private suspend fun methodPausedTasks(call: MethodCall): List<String> =
        withContext(defaultScope.coroutineContext) {
            val group = call.arguments as String?
            NativeStore.getInstance(applicationContext)
                .getAllPausedTasks(group)
                .map { bdJson.encodeToString(it) }
        }

    private suspend fun methodGetResumeData(call: MethodCall): String? =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as String
            NativeStore.getInstance(applicationContext)
                .getResumeData(taskId)
                ?.let { bdJson.encodeToString(it) }
        }

    private suspend fun methodSetResumeData(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val raw = call.arguments as String
            val resumeData = bdJson.decodeFromString<ResumeData>(raw)
            NativeStore.getInstance(applicationContext).putResumeData(resumeData)
            true
        }

    private suspend fun methodRemoveResumeData(call: MethodCall): Any? =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as String?
            val store = NativeStore.getInstance(applicationContext)
            if (taskId == null) {
                store.clearResumeData()
            } else {
                store.deleteResumeData(taskId)
            }
            null
        }

    /**
     * Starts a list of tasks, passed as a JSON string representing a list of [Task] objects.
     *
     * Returns a list of booleans indicating the success of each individual enqueue operation.
     */
    private suspend fun methodEnqueueAll(call: MethodCall): List<Boolean> =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as List<*>
            val taskListJsonString = args[0] as String
            val notificationConfigListJsonString = args[1] as String
            try {
                val tasks = bdJson.decodeFromString<List<Task>>(taskListJsonString)
                val notificationConfigs =
                    bdJson.decodeFromString<List<NotificationConfig?>>(
                        notificationConfigListJsonString
                    )
                val results = mutableListOf<Boolean>()
                for ((index, task) in tasks.withIndex()) {
                    val notificationConfig = notificationConfigs.getOrNull(index)
                    val notificationConfigJsonString =
                        notificationConfig?.let { bdJson.encodeToString(it) }
                    var success = false
                    try {
                        success = enqueueValidatedTask(
                            task = task,
                            notificationConfigJsonString = notificationConfigJsonString,
                            resumeData = null,
                            isResume = false
                        )
                    } catch (e: Exception) {
                        Log.e(TAG, "Error processing task ${task.taskId}: ${e.message}")
                    }
                    results.add(success)
                }
                results
            } catch (e: Exception) {
                Log.e(TAG, "Error decoding JSON: ${e.message}")
                emptyList() // Return an empty list on error
            }
        }

    /**
     * Resets the download worker by cancelling all ongoing download tasks for the group
     *
     * Returns the number of tasks canceled
     */
    private suspend fun methodReset(call: MethodCall): Int = withContext(defaultScope.coroutineContext) {
        val group = call.arguments as String
        val dependentCount = NativeDependent.resetGroup(applicationContext, group)
        val logicalCount = LogicalTaskManager.reset(applicationContext, group)
        val retryCount = NativeRetry.resetGroup(applicationContext, group)
        val scheduledCount = NativeScheduled.resetGroup(applicationContext, group)
        withHoldingQueueLock(applicationContext) { hq ->
            var counter = dependentCount + logicalCount + retryCount + scheduledCount + (hq?.cancelAllTasks(applicationContext, group) ?: 0)
            val prefs = PreferenceManager.getDefaultSharedPreferences(applicationContext)
            val nativeStore = NativeStore.getInstance(applicationContext)
            val pausedTasksInGroup = nativeStore.getAllPausedTasks(group)
            for (pausedTask in pausedTasksInGroup) {
                cancelInactiveTask(applicationContext, pausedTask)
                val notificationGroup =
                    NotificationService.groupNotificationWithTaskId(pausedTask.taskId)
                with(NotificationManagerCompat.from(applicationContext)) {
                    if (notificationGroup == null) {
                        cancel(pausedTask.taskId.hashCode())
                    } else {
                        NotificationService.createUpdateNotificationWorker(
                            applicationContext,
                            bdJson.encodeToString(pausedTask),
                            bdJson.encodeToString(notificationGroup.notificationConfig),
                            TaskStatus.canceled.ordinal
                        )
                    }
                }
                counter++
            }
            val deletedResumeData = nativeStore.deleteResumeDataForGroup(group)
            for (rd in deletedResumeData) {
                deleteTempFilesForResumeData(applicationContext, rd.task, rd)
            }
            nativeStore.deletePausedTasksForGroup(group)
            val tasksMap = nativeStore.getAllTasks()
            val workManager = WorkManager.getInstance(applicationContext)
            val workInfos = workManager.getWorkInfosByTag(TAG).get()
                .filter { !it.state.isFinished && it.tags.contains("group=$group") }
            for (workInfo in workInfos) {
                val tags = workInfo.tags.filter { it.contains("taskId=") }
                if (tags.isNotEmpty()) {
                    val taskId = tags.first().substring(7)
                    val task = tasksMap[taskId]
                    if (task != null) {
                        if (task.logicalParentId() != null) {
                            workManager.cancelWorkById(workInfo.id)
                            continue
                        }
                        canceledTaskIds.add(task.taskId)
                        val releaseSlot = releaseSlotAtCancel(workInfo.id.toString())
                        processStatusUpdate(
                            task,
                            TaskStatus.canceled,
                            prefs,
                            context = applicationContext
                        )
                        if (releaseSlot) {
                            hq?.taskFinished(task)
                        }
                    }
                }
                workManager.cancelWorkById(workInfo.id)
                counter++
            }
            if (Build.VERSION.SDK_INT >= 34) {
                val jobScheduler =
                    applicationContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                val jobs = jobScheduler.allPendingJobs
                for (jobInfo in jobs) {
                    val taskJson = jobInfo.extras.getString(TaskWorker.keyTask)
                    if (taskJson != null) {
                        try {
                            val task = bdJson.decodeFromString<Task>(taskJson)
                            if (task.group == group) {
                                if (task.logicalParentId() != null) {
                                    jobScheduler.cancel(jobInfo.id)
                                    continue
                                }
                                canceledTaskIds.add(task.taskId)
                                processStatusUpdate(
                                    task,
                                    TaskStatus.canceled,
                                    prefs,
                                    context = applicationContext
                                )
                                hq?.taskFinished(task)
                                // remove outstanding notification for task or group
                                val notificationGroup =
                                    NotificationService.groupNotificationWithTaskId(task.taskId)
                                with(NotificationManagerCompat.from(applicationContext)) {
                                    if (notificationGroup == null) {
                                        cancel(task.taskId.hashCode())
                                    } else {
                                        // update notification for group
                                        NotificationService.createUpdateNotificationWorker(
                                            applicationContext,
                                            bdJson.encodeToString(task),
                                            bdJson.encodeToString(notificationGroup.notificationConfig),
                                            TaskStatus.canceled.ordinal
                                        )
                                    }
                                }
                                jobScheduler.cancel(jobInfo.id)
                                counter++
                            }
                        } catch (e: Exception) {
                            Log.e(TAG, "Error decoding task from JobScheduler: $e")
                        }
                    }
                }
            }
            Log.v(TAG, "methodReset removed $counter unfinished tasks in group $group")
            counter
        }
    }

    /**
     * Returns a list of tasks for all tasks in progress, as a list of JSON strings,
     * optionally filtered by group
     */
    private suspend fun methodAllTasks(call: MethodCall): List<String> =
        withContext(defaultScope.coroutineContext) {
            val (group, includeWaitingToRetry) = when (val args = call.arguments) {
                is List<*> -> (args.getOrNull(0) as String?) to (args.getOrNull(1) as? Boolean ?: true)
                is String? -> args to true
                else -> null to true
            }
            val logicalTasks = LogicalTaskManager.allTasks(applicationContext, group)
            val scheduledTasks = NativeScheduled.allTasks(applicationContext, group)
            val dependentTasks = NativeDependent.allTasks(applicationContext, group)
            val retryTasks = if (includeWaitingToRetry) {
                NativeRetry.allTasks(applicationContext, group)
            } else {
                emptyList()
            }
            withHoldingQueueLock(applicationContext) { hq ->
                val seenTaskIds = HashSet<String>()
                val tasksAsListOfJsonStrings = mutableListOf<String>()
                for (logicalTask in logicalTasks) {
                    if (seenTaskIds.add(logicalTask.taskId)) {
                        tasksAsListOfJsonStrings.add(bdJson.encodeToString(logicalTask))
                    }
                }
                for (scheduledTask in scheduledTasks) {
                    if (scheduledTask.logicalParentId() == null && seenTaskIds.add(scheduledTask.taskId)) {
                        tasksAsListOfJsonStrings.add(bdJson.encodeToString(scheduledTask))
                    }
                }
                for (dependentTask in dependentTasks) {
                    if (dependentTask.logicalParentId() == null && seenTaskIds.add(dependentTask.taskId)) {
                        tasksAsListOfJsonStrings.add(bdJson.encodeToString(dependentTask))
                    }
                }
                for (retryTask in retryTasks) {
                    if (retryTask.logicalParentId() == null && seenTaskIds.add(retryTask.taskId)) {
                        tasksAsListOfJsonStrings.add(bdJson.encodeToString(retryTask))
                    }
                }
                hq?.allTasks(group)
                    ?.filter { it.logicalParentId() == null }
                    ?.forEach {
                        if (seenTaskIds.add(it.taskId)) {
                            tasksAsListOfJsonStrings.add(bdJson.encodeToString(it))
                        }
                    }
                val workManager = WorkManager.getInstance(applicationContext)
                val workInfos = workManager.getWorkInfosByTag(TAG).get()
                    .filter { !it.state.isFinished && (group == null || it.tags.contains("group=$group")) }
                val tasksMap = NativeStore.getInstance(applicationContext).getAllTasks()
                for (workInfo in workInfos) {
                    val tags = workInfo.tags.filter { it.contains("taskId=") }
                    if (tags.isNotEmpty()) {
                        val taskId = tags.first().substring(7)
                        val task = tasksMap[taskId]
                        if (task != null && task.logicalParentId() == null && seenTaskIds.add(task.taskId)) {
                            tasksAsListOfJsonStrings.add(bdJson.encodeToString(task))
                        }
                    }
                }
                if (Build.VERSION.SDK_INT >= 34) {
                    val jobScheduler =
                        applicationContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                    val jobs = jobScheduler.allPendingJobs
                    for (jobInfo in jobs) {
                        val taskJson = jobInfo.extras.getString(TaskWorker.keyTask)
                        if (taskJson != null) {
                            try {
                                val task = bdJson.decodeFromString<Task>(taskJson)
                                if ((group == null || task.group == group) &&
                                    task.logicalParentId() == null &&
                                    seenTaskIds.add(task.taskId)
                                ) {
                                    tasksAsListOfJsonStrings.add(taskJson)
                                }
                            } catch (e: Exception) {
                                Log.e(TAG, "Error decoding task from JobScheduler: $e")
                            }
                        }
                    }
                }
                Log.v(
                    TAG,
                    "Returning ${tasksAsListOfJsonStrings.size} unfinished tasks in group $group"
                )
                tasksAsListOfJsonStrings
            }
        }

    /**
     * Cancels ongoing tasks whose taskId is in the list provided with this call
     *
     * Returns true if all cancellations were successful
     */
    private suspend fun methodCancelTasksWithIds(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            @Suppress("UNCHECKED_CAST") val taskIds = call.arguments as List<String>
            cancelTasksWithIds(applicationContext, taskIds)
        }

    /**
     * Kills task with taskId provided as argument in call
     *
     * Killing differs from canceling in that it only removes the task from the WorkManager
     * schedule, without emitting any status updates. It is used to prevent the WorkManager from
     * rescheduling WorkManager tasks that are canceled because a constraint is no longer met, e.g.
     * network disconnect. We want to handle such errors ourselves, using our retry mechanism,
     * and not let the WorkManager reschedule those tasks.  The killTask method is therefore called
     * whenever a task emits a 'failed' update, as we have no way to determine if the task failed
     * with the worker 'SUCCESS' or with the worker 'CANCELED'
     */
    private suspend fun methodKillTaskWithId(call: MethodCall): Any? {
        val taskId = call.arguments as String
        withContext(defaultScope.coroutineContext) {
            if (Build.VERSION.SDK_INT >= 34) {
                val jobScheduler =
                    applicationContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                jobScheduler.getPendingJob(taskId.hashCode())?.let { jobInfo ->
                    val taskJson = jobInfo.extras.getString(TaskWorker.keyTask)
                    if (taskJson != null) {
                        try {
                            val task = bdJson.decodeFromString<Task>(taskJson)
                            if (task.taskId == taskId) {
                                jobScheduler.cancel(jobInfo.id)
                            }
                        } catch (_: Exception) {
                        }
                    }
                }
            }
            val workManager = WorkManager.getInstance(applicationContext)
            val operation = workManager.cancelAllWorkByTag("taskId=$taskId")
            try {
                operation.result.get()
            } catch (_: Throwable) {
                Log.w(
                    TAG,
                    "Could not kill task wih id $taskId in operation: $operation"
                )
            }
        }
        return null
    }

    /**
     * Store the tempFilePath config in shared preferences
     */
    private suspend fun methodConfigTempFilePath(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigTempFilePath, call.arguments as String?)
        }
        return null
    }

    /** Returns Task for this taskId, or nil */
    private suspend fun methodTaskForId(call: MethodCall): String? =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as String
            Log.v(TAG, "Returning task for taskId $taskId")
            val logicalTask = LogicalTaskManager.taskForId(applicationContext, taskId)
            if (logicalTask != null) {
                return@withContext bdJson.encodeToString(logicalTask)
            }
            val scheduledTask = NativeScheduled.taskForId(applicationContext, taskId)
                ?.takeIf { it.logicalParentId() == null }
            if (scheduledTask != null) {
                return@withContext bdJson.encodeToString(scheduledTask)
            }
            val dependentTask = NativeDependent.taskForId(applicationContext, taskId)
                ?.takeIf { it.logicalParentId() == null }
            if (dependentTask != null) {
                return@withContext bdJson.encodeToString(dependentTask)
            }
            val retryTask = NativeRetry.taskForId(applicationContext, taskId)
                ?.takeIf { it.logicalParentId() == null }
            if (retryTask != null) {
                return@withContext bdJson.encodeToString(retryTask)
            }
            withHoldingQueueLock(applicationContext) { hq ->
                val nativeStore = NativeStore.getInstance(applicationContext)
                val foundTask = (hq?.taskForId(taskId)
                    ?: nativeStore.getTask(taskId)
                    ?: nativeStore.getPausedTask(taskId))
                    ?.takeIf { it.logicalParentId() == null }
                foundTask?.let { bdJson.encodeToString(it) }
            }
        }

    /**
     * Marks the taskId for pausing
     *
     * The pause action is taken in the [TaskWorker] or [LogicalTaskManager]
     */
    private suspend fun methodPause(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as String
            pauseSingleTask(applicationContext, taskId)
        }

    /**
     * Marks all taskIds for pausing
     */
    private suspend fun methodPauseAll(call: MethodCall): List<Boolean> =
        withContext(defaultScope.coroutineContext) {
            val taskIds = call.arguments as? List<*> ?: throw MethodCallException(
                "INVALID_ARGUMENT",
                "Expected a list of task IDs",
                null
            )
            taskIds.map { taskId ->
                if (taskId is String) {
                    pauseSingleTask(applicationContext, taskId)
                } else {
                    false
                }
            }
        }

    /**
     * Update the notification for this task
     *
     * Args are:
     * - task
     * - notificationConfig (cannot be null)
     * - taskStatus as ordinal in TaskStatus enum. If null, delete the notification
     */
    private suspend fun methodUpdateNotification(call: MethodCall): Any? =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as List<*>
            val taskJsonMapString = args[0] as String
            val notificationConfigJsonString = args[1] as String
            val taskStatusOrdinal = args[2] as Int?
            if (taskStatusOrdinal == null ||
                TaskStatus.entries.getOrNull(taskStatusOrdinal)?.isFinalState() == true
            ) {
                runCatching { bdJson.decodeFromString<Task>(taskJsonMapString) }.getOrNull()
                    ?.let { task ->
                        val nativeStore = NativeStore.getInstance(applicationContext)
                        nativeStore.deletePausedTask(task.taskId)
                        nativeStore.deleteResumeData(task.taskId)
                    }
            }
            NotificationService.createUpdateNotificationWorker(
                applicationContext,
                taskJsonMapString,
                notificationConfigJsonString,
                taskStatusOrdinal
            )
            null
        }


    /**
     * Resume data is managed natively on Android; returns an empty JSON object.
     */
    private fun methodPopResumeData(): String = "{}"

    /**
     * Returns a JSON String of a map of [Task] and [TaskStatus], keyed by taskId, stored
     * locally because they could not be delivered to the Dart side.
     * Local storage of this map is then cleared
     */
    private suspend fun methodPopStatusUpdates(): String {
        return withContext(defaultScope.coroutineContext) {
            popLocalStorage(NativeStoreNamespaces.STATUS_UPDATES)
        }
    }

    /**
     * Returns a JSON String of a map of [ResumeData], keyed by taskId, that has been stored
     * locally because they could not be delivered to the Dart side.
     * Local storage of this map is then cleared
     */
    private suspend fun methodPopProgressUpdates(): String {
        return withContext(defaultScope.coroutineContext) {
            popLocalStorage(NativeStoreNamespaces.PROGRESS_UPDATES)
        }
    }

    /**
     * Pops and returns locally stored data for [namespace] as a JSON String
     *
     * The Json string represents a Map, keyed by TaskId, where each item is a Json representation
     * of the object stored, e.g. a [TaskStatusUpdate]
     */
    private fun popLocalStorage(namespace: String): String {
        val map = NativeStore.getInstance(applicationContext).popAll(namespace)
        return bdJson.encodeToString<Map<String, String>>(map)
    }

    /**
     * Move a file to Android scoped/shared storage and return the path to that file, or null
     *
     * Call arguments:
     * - filePath (String): full path to file to be moved
     * - destination (Int as index into [SharedStorage] enum)
     * - directory (String): subdirectory within scoped storage
     * - mimeType (String?): mimeType of the file, overrides derived mimeType
     * - asUriString (Boolean): if set, returns the path not as a filePath but as a Uri
     */
    private suspend fun methodMoveToSharedStorage(call: MethodCall): String? =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as List<*>
            val filePath = args[0] as String
            val destination = SharedStorage.entries[args[1] as Int]
            val directory = args[2] as String
            val mimeType = args[3] as String?
            val asUriString = args[4] as Boolean
            // first check and potentially ask for permissions
            val status = PermissionsService.getPermissionStatus(
                applicationContext,
                PermissionType.androidSharedStorage
            )
            if (status == PermissionStatus.granted) {
                moveToSharedStorage(
                    applicationContext,
                    filePath,
                    destination,
                    directory,
                    mimeType,
                    asUriString
                )
            } else {
                Log.i(TAG, "No permission to move to shared storage")
                null
            }
        }

    /**
     * Returns path to file in Android scoped/shared storage, or null
     *
     * If asAndroidUri is true, returns the URI if possible, otherwise falls back to file path
     *
     * Call arguments:
     * - filePath (String): full path to file (only the name is used)
     * - destination (Int as index into [SharedStorage] enum)
     * - directory (String): subdirectory within scoped storage (ignored for Q+)
     * - asUriString (Boolean): if true, returns the URI instead of the path
     *
     * For Android Q+ uses the MediaStore, matching on filename only, i.e. ignoring
     * the directory
     */
    private suspend fun methodPathInSharedStorage(call: MethodCall): String? {
        val args = call.arguments as List<*>
        val filePath = args[0] as String
        val destination = SharedStorage.entries[args[1] as Int]
        val directory = args[2] as String
        val asUriString = args[3] as Boolean
        return withContext(defaultScope.coroutineContext) {
            pathInSharedStorage(
                applicationContext,
                filePath,
                destination,
                directory,
                asUriString
            )
        }
    }

    /**
     * Open the file represented by the task, with optional mimeType
     *
     * Call arguments are [taskJsonMapString, filename, mimeType] with precondition that either
     * task or filename is not null
     */
    private fun methodOpenFile(call: MethodCall): Boolean {
        val args = call.arguments as List<*>
        val taskJsonMapString = args[0] as String?
        val task =
            if (taskJsonMapString != null) bdJson.decodeFromString<Task>(taskJsonMapString) else null
        val explicitFilePath = args[1] as String?
        val filePath = explicitFilePath ?: run {
            val t = task ?: return false
            if (t.isUriTask()) {
                val (_, uri) = UriUtils.unpack(t.filename)
                uri?.toString() ?: t.filePath(applicationContext)
            } else {
                t.filePath(applicationContext)
            }
        }
        val mimeType = args[2] as String? ?: getMimeType(filePath)
        return if (activity != null) {
            doOpenFile(activity!!, filePath, mimeType, if (explicitFilePath == null) task else null)
        } else false
    }

    /**
     * Set WiFi requirement globally, based on requirement.
     *
     * Affects future tasks and reschedules enqueued, inactive tasks
     * with the new setting.
     * Reschedules active tasks if rescheduleRunning is true,
     * otherwise leaves those running with their prior setting
     *
     * - requirement is first argument (enum)
     * - rescheduleRunning is second argument (bool)
     *
     * Returns true always
     */
    private suspend fun methodRequireWiFi(call: MethodCall): Boolean = withContext(defaultScope.coroutineContext) {
        val args = call.arguments as List<*>
        val newRequireWiFi = RequireWiFi.entries[args[0] as Int]
        val rescheduleRunning = args[1] as Boolean
        val alsoRestartUploads = args[2] as Boolean
        WiFi.requireWiFiChange(
            RequireWiFiChange(
                applicationContext,
                newRequireWiFi,
                rescheduleRunning,
                alsoRestartUploads
            )
        )
        true
    }

    /**
     * Returns the current global setting for 'requireWiFi', as an ordinal
     */
    private suspend fun methodGetRequireWiFiSetting(): Int {
        return withContext(defaultScope.coroutineContext) {
            PreferenceManager.getDefaultSharedPreferences(applicationContext).getInt(
                keyRequireWiFi, 0
            )
        }
    }

    /**
     * Update the status of one chunk (part of a ParallelDownloadTask), and returns
     * the status of the parent task based on the 'sum' of its children, or null
     * if unchanged
     *
     * Arguments are the parent TaskId, chunk taskId, taskStatusOrdinal
     */
    private suspend fun methodUpdateChunkStatus(call: MethodCall): Any? = withContext(defaultScope.coroutineContext) {
        val args = call.arguments as List<*>
        val taskId = args[0] as String
        val chunkTaskId = args[1] as String
        val statusOrdinal = args[2] as Int
        val exceptionJson = args[3] as String?
        try {
            val exception = if (exceptionJson != null) {
                bdJson.decodeFromString<TaskException>(exceptionJson)
            } else null
            val responseBody = args[4] as String?
            parallelDownloadTaskWorkers[taskId]?.chunkStatusUpdate(
                chunkTaskId,
                TaskStatus.entries[statusOrdinal],
                exception,
                responseBody
            )
        } catch (e: Exception) {
            Log.w(TAG, "Exception $e")
            Log.w(TAG, "exceptionJson = $exceptionJson")
            e.printStackTrace()
        }
        null
    }

    /**
     * Update the progress of one chunk (part of a ParallelDownloadTask), and returns
     * the progress of the parent task based on the average of its children
     *
     * Arguments are the parent [TaskId, chunk taskId, progress]
     */
    private suspend fun methodUpdateChunkProgress(call: MethodCall): Any? = withContext(defaultScope.coroutineContext) {
        val args = call.arguments as List<*>
        val taskId = args[0] as String
        val chunkTaskId = args[1] as String
        val progress = args[2] as Double
        parallelDownloadTaskWorkers[taskId]?.chunkProgressUpdate(
            chunkTaskId,
            progress
        )
        null
    }

    /**
     * Return [PermissionStatus] for this [PermissionType]
     */
    private fun methodPermissionStatus(call: MethodCall): Int {
        val permissionType = PermissionType.entries[call.arguments as Int]
        return PermissionsService.getPermissionStatus(
            applicationContext,
            permissionType
        ).ordinal
    }

    /**
     * Request permission for this [PermissionType]
     *
     * Returns true if request was submitted successfully, and the
     * Flutter side should wait for completion via the background
     * channel method "permissionRequestResult"
     */
    private fun methodRequestPermission(call: MethodCall): Boolean {
        val permissionType = PermissionType.entries[call.arguments as Int]
        return PermissionsService.requestPermission(this, permissionType)
    }

    /**
     * Returns true if you should show a rationale for this [PermissionType]
     */
    private fun methodShouldShowPermissionRationale(call: MethodCall): Boolean {
        val permissionType = PermissionType.entries[call.arguments as Int]
        return PermissionsService.shouldShowRequestPermissionRationale(
            this,
            permissionType
        )
    }

    /**
     * Returns the [TaskWorker] timeout value in milliseconds
     *
     * For testing only
     */
    private fun methodGetTaskTimeout(): Long {
        return TaskRunner.taskTimeoutMillis
    }

    /**
     * Store rawHandle for callbackDispatcher in shared preferences
     *
     * Dispatcher is called just before passing callback via methodChannel, to ensure
     * that Dart is listening to the methodChannel before calling the callback.
     */
    private suspend fun methodRegisterCallbackDispatcher(call: MethodCall): Any? {
        val handle = (call.arguments as? Number)?.toLong()
        return withContext(defaultScope.coroutineContext) {
            val prefs = PreferenceManager.getDefaultSharedPreferences(applicationContext)
            val committed = prefs.edit().apply {
                if (handle != null) {
                    Log.d(TAG, "Registering callbackDispatcher handle $handle")
                    putLong(keyCallbackDispatcherRawHandle, handle)
                } else {
                    remove(keyCallbackDispatcherRawHandle)
                }
            }.commit()
            // the Dart side keeps the handle, and stops registering it, only when this is true
            handle != null && committed
        }
    }

    private suspend fun methodRegisterLogicalTaskHandler(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as List<*>
            val protocol = args[0] as String
            val rawHandle = (args[1] as? Number)?.toLong() ?: return@withContext false
            val registerPlugins = args.getOrNull(2) as? Boolean ?: false
            LogicalTaskManager.registerHandler(
                applicationContext,
                protocol,
                rawHandle,
                registerPlugins
            )
        }

    private suspend fun methodUnregisterLogicalTaskHandler(call: MethodCall): Any? =
        withContext(defaultScope.coroutineContext) {
            val protocol = call.arguments as String
            LogicalTaskManager.unregisterHandler(applicationContext, protocol)
            null
        }

    private suspend fun methodResumeLogicalTask(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as List<*>
            val taskJsonString = args[0] as String
            val notificationConfigJsonString = args.getOrNull(1) as String?
            val task = bdJson.decodeFromString<Task>(taskJsonString)
            LogicalTaskManager.resume(
                applicationContext,
                task,
                notificationConfigJsonString,
                plugin = this@BDPlugin
            )
        }


    /**
     * Store foregroundFileSize in shared preferences
     *
     * The value is in MB, or -1 to disable foreground always, and
     * is retrieved in [TaskWorker.doWork]
     */
    private suspend fun methodConfigForegroundFileSize(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            val fileSize = call.arguments as Int
            updateSharedPreferences(keyConfigForegroundFileSize, fileSize)
            val msg = when (fileSize) {
                0 -> "Enabled foreground mode for all tasks"
                -1 -> "Disabled foreground mode for all tasks"
                else -> "Set foreground file size threshold to $fileSize MB"
            }
            Log.v(TAG, msg)
        }
        return null
    }

    /**
     * Store the proxy address config in shared preferences
     */
    private suspend fun methodConfigProxyAddress(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            PreferenceManager.getDefaultSharedPreferences(applicationContext).edit().apply {
                val address = call.arguments as String?
                if (address != null) {
                    putString(keyConfigProxyAddress, address)
                } else {
                    remove(keyConfigProxyAddress)
                }
                apply()
            }
        }
        return null
    }

    /**
     * Store the proxy port config in shared preferences
     */
    private suspend fun methodConfigProxyPort(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigProxyPort, call.arguments as Int?)
        }
        return null
    }

    /**
     * Store the requestTimeout config in shared preferences
     */
    private suspend fun methodConfigRequestTimeout(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigRequestTimeout, call.arguments as Int?)
        }
        return null
    }

    /**
     * Bypass the certificate validation (debuggable builds only, plugin-scoped)
     */
    private suspend fun methodConfigBypassTLSCertificateValidation(): Any? {
        if (!isDebuggableApp(applicationContext)) {
            Log.e(TAG, "Refusing to bypass TLS certificate validation in a non-debuggable build")
            return null
        }
        withContext(defaultScope.coroutineContext) {
            acceptUntrustedCertificates(applicationContext)
        }
        return null
    }

    /**
     * Store the availableSpace config in shared preferences
     */
    private suspend fun methodConfigCheckAvailableSpace(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigCheckAvailableSpace, call.arguments as Int?)
        }
        return null
    }

    /**
     * Store the useCacheDir config in shared preferences
     */
    private suspend fun methodConfigUseCacheDir(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigUseCacheDir, call.arguments as Int?)
        }
        return null
    }

    /**
     * Store the useExternalStorage config in shared preferences
     */
    private suspend fun methodConfigUseExternalStorage(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigUseExternalStorage, call.arguments as Int?)
        }
        return null
    }


    /**
     * Configure the holding queue
     */
    private suspend fun methodConfigHoldingQueue(call: MethodCall): Any? =
        withContext(defaultScope.coroutineContext) {
            val arguments = call.arguments as List<*>
            val prefs = PreferenceManager.getDefaultSharedPreferences(applicationContext)
            if (arguments.isEmpty()) { // deactivate the holding queue and flush remaining held tasks
                ensureHoldingQueue(applicationContext)
                prefs.edit().apply {
                    putBoolean(keyConfigHoldingQueueActive, false)
                    remove(keyConfigHoldingQueueMaxConcurrent)
                    remove(keyConfigHoldingQueueMaxConcurrentByHost)
                    remove(keyConfigHoldingQueueMaxConcurrentByGroup)
                    commit()
                }
                val oldHq = synchronized(holdingQueueInitLock) {
                    holdingQueue.also { holdingQueue = null }
                }
                oldHq?.shutdownAndDrain()
            } else {
                val max = arguments[0] as Int
                val maxHost = arguments[1] as Int
                val maxGroup = arguments[2] as Int
                prefs.edit().apply {
                    putBoolean(keyConfigHoldingQueueActive, true)
                    putInt(keyConfigHoldingQueueMaxConcurrent, max)
                    putInt(keyConfigHoldingQueueMaxConcurrentByHost, maxHost)
                    putInt(keyConfigHoldingQueueMaxConcurrentByGroup, maxGroup)
                    commit()
                }
                val hq = ensureHoldingQueue(applicationContext)
                    ?: throw IllegalStateException("HoldingQueue failed to initialize")
                hq.reconfigure(max, maxHost, maxGroup)
            }
            null
        }

    /**
     * Return the Android API version integer as a String
     */
    private fun methodPlatformVersion(): String {
        return "${Build.VERSION.SDK_INT}"
    }


    /**
     * Sets or resets flag to force failing posting on background channel
     *
     * For testing only
     * Arguments are
     * - task as Json String
     * - content disposition, or empty for none
     *
     * Returns suggested filename for this task, based on the task & content disposition
     */
    private fun methodForceFailPostOnBackgroundChannel(call: MethodCall): Any? {
        forceFailPostOnBackgroundChannel = call.arguments as Boolean
        return null
    }

    /**
     * Tests the content-disposition and url translation
     *
     * For testing only
     *
     */
    private fun methodTestSuggestedFilename(call: MethodCall): String {
        val args = call.arguments as List<*>
        val taskJsonMapString = args[0] as String
        val contentDisposition = args[1] as String
        val task = bdJson.decodeFromString<Task>(taskJsonMapString)
        val h = if (contentDisposition.isNotEmpty()) mutableMapOf(
            "Content-Disposition" to mutableListOf(contentDisposition)
        ) else mutableMapOf("" to mutableListOf())
        val t = task.withSuggestedFilenameFromResponseHeaders(applicationContext, h)
        return t.filename
    }

    /**
     * Helper function to update or delete the [value] in shared preferences under [key]
     *
     * If [value] is null, the [key] is deleted
     */
    private fun updateSharedPreferences(key: String, value: Int?) {
        PreferenceManager.getDefaultSharedPreferences(applicationContext).edit().apply {
            if (value != null) {
                putInt(key, value)
            } else {
                remove(key)
            }
            apply()
        }
        Log.d(TAG, "Setting preference key $key to $value")
    }


    /**
     * Helper function to update or delete the [value] String in shared preferences under [key]
     *
     * If [value] is null, the [key] is deleted
     */
    private fun updateSharedPreferences(key: String, value: String?) {
        PreferenceManager.getDefaultSharedPreferences(applicationContext).edit().apply {
            if (value != null) {
                putString(key, value)
            } else {
                remove(key)
            }
            apply()
        }
        Log.d(TAG, "Setting preference key $key to $value")
    }


    /**
     * Store the skipExistingFiles config in shared preferences
     */
    private suspend fun methodConfigSkipExistingFiles(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigSkipExistingFiles, call.arguments as Int?)
        }
        return null
    }

// ActivityAware implementation to capture Activity context needed for permissions and intents

    /**
     * Handle intent if received from tapping a notification
     *
     * This may be called on startup of the application and at that time the [backgroundChannel] and
     * its listener may not have been initialized yet. This function therefore includes retry logic.
     */
    private fun handleIntent(intent: Intent?): Boolean {
        if (intent != null && intent.action == NotificationReceiver.actionTap) {
            if ((intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) {
                return false
            }
            if (!intent.hasExtra(NotificationReceiver.keyNotificationId)) {
                return false
            }
            val requestedNotificationId =
                intent.getIntExtra(NotificationReceiver.keyNotificationId, 0)
            val tapToken = intent.getStringExtra(NotificationReceiver.keyTapToken)
            val storedTap = NotificationTapStore.resolve(
                applicationContext,
                requestedNotificationId,
                tapToken
            ) ?: return false
            intent.removeExtra(NotificationReceiver.keyTapToken)

            val taskJsonMapString = storedTap.taskJson
            val notificationTypeOrdinal = storedTap.notificationTypeOrdinal
            val notificationId = storedTap.notificationId
            // only process notificationTap and tapOpensFile if we have task data
            if (taskJsonMapString.isNotEmpty()) {
                CoroutineScope(Dispatchers.Default).launch {
                    var retries = 0
                    var success = false
                    while (retries < 5 && !success) {
                        try {
                            if (backgroundChannel != null) {
                                val resultCompleter = CompletableDeferred<Boolean>()
                                withContext(Dispatchers.Main) {
                                    backgroundChannel?.invokeMethod(
                                        "notificationTap",
                                        listOf(taskJsonMapString, notificationTypeOrdinal),
                                        FlutterBooleanResultHandler(resultCompleter)
                                    )
                                }
                                success = resultCompleter.await()
                            }
                        } catch (e: Exception) {
                            Log.v(TAG, "Exception in handleIntent: $e")
                        }
                        if (!success) {
                            delay(timeMillis = 100L shl (retries))
                            retries++
                        }
                    }
                }
                // check for 'tapOpensFile'
                if (notificationTypeOrdinal == NotificationType.complete.ordinal) {
                    try {
                        val task = bdJson.decodeFromString<Task>(taskJsonMapString)
                        val notificationConfigJsonString = storedTap.notificationConfigJson
                        val notificationConfig =
                            if (notificationConfigJsonString != null) bdJson.decodeFromString<NotificationConfig>(
                                notificationConfigJsonString
                            )
                            else null
                        if (notificationConfig?.tapOpensFile == true && activity != null) {
                            val filePathOrUri = if (task.isUriTask()) {
                                val (_, uri) = UriUtils.unpack(task.filename)
                                uri?.toString() ?: task.filePath(activity!!)
                            } else {
                                task.filePath(activity!!)
                            }
                            doOpenFile(activity!!, filePathOrUri, getMimeType(filePathOrUri), task)
                        }
                    } catch (e: Exception) {
                        Log.w(TAG, "Failed to open file from notification tap: $e")
                    }
                }
            }
            // dismiss notification if it is a 'complete' or 'error' notification
            if (notificationId != 0 &&
                (notificationTypeOrdinal == NotificationType.complete.ordinal || notificationTypeOrdinal == NotificationType.error.ordinal)
            ) {
                with(NotificationManagerCompat.from(applicationContext)) {
                    cancel(notificationId)
                }
            }
            return true
        }
        return false
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attach(binding)
        handleIntent(binding.activity.intent)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detach()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attach(binding)
    }

    override fun onDetachedFromActivity() {
        detach()
    }


    /**
     * Attach to activity
     */
    private fun attach(binding: ActivityPluginBinding) {
        detach()
        activity = binding.activity
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
        binding.addActivityResultListener(this)
        binding.addOnNewIntentListener(newIntentListener)
        // store localized strings so they can be used in notifications even when the
        // activity is not alive
        notificationButtonText["Cancel"] =
            activity!!.getString(R.string.bg_downloader_cancel)
        notificationButtonText["Pause"] = activity!!.getString(R.string.bg_downloader_pause)
        notificationButtonText["Resume"] =
            activity!!.getString(R.string.bg_downloader_resume)
    }

    /**
     * Detach from activity and unregister listeners
     */
    private fun detach() {
        activityBinding?.let { binding ->
            binding.removeRequestPermissionsResultListener(this)
            binding.removeActivityResultListener(this)
            binding.removeOnNewIntentListener(newIntentListener)
        }
        activityBinding = null
        activity = null
    }

    /**
     * Receives onRequestPermissionsResult and passes this to the
     * [PermissionsService]
     */
    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ): Boolean {
        return PermissionsService.onRequestPermissionsResult(
            this,
            requestCode,
            grantResults
        )
    }

    /**
     * Handle other onActivityResult calls not related to permissions
     */
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (DirectoryPicker.handleActivityResult(
                applicationContext,
                requestCode,
                resultCode,
                data
            )
        ) {
            return true
        } else if (FilePicker.handleActivityResult(
                applicationContext,
                requestCode,
                resultCode,
                data
            )
        ) {
            return true
        }
        return false
    }
}
