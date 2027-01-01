package com.bbflight.background_downloader

import android.app.Activity
import android.app.Notification
import android.app.NotificationManager
import android.app.job.JobScheduler
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.NetworkRequest
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.preference.PreferenceManager
import androidx.work.WorkManager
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
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap


/**
 * Custom exception for method call errors
 */
class MethodCallException(val errorCode: String, val errorMessage: String?, val errorDetails: Any?) :
    Exception(errorMessage)

internal data class ParsedTaskRecordDelete(
    val taskId: String?,
    val group: String?,
    val taskIds: List<String>?
)

internal fun parseTaskRecordDeleteArgs(arguments: Any?): ParsedTaskRecordDelete? {
    val args = arguments as? List<*> ?: return null
    if (args.size != 3) return null
    val rawTaskId = args[0]
    if (rawTaskId != null && rawTaskId !is String) return null
    val rawGroup = args[1]
    if (rawGroup != null && rawGroup !is String) return null
    val rawTaskIds = args[2]
    val taskIds: List<String>? = when (rawTaskIds) {
        null -> null
        is List<*> -> {
            val parsed = ArrayList<String>(rawTaskIds.size)
            for (item in rawTaskIds) {
                val str = item as? String ?: return null
                parsed.add(str)
            }
            parsed
        }
        else -> return null
    }
    return ParsedTaskRecordDelete(
        taskId = rawTaskId,
        group = rawGroup,
        taskIds = taskIds
    )
}

/**
 * Entry-point for Android native side of the plugin
 *
 * Manages the task coordinator bridge and the interface to Dart. Actual transfer work runs in
 * [TransferWorker] and [UIDTJobService].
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
        const val keyConfigAllowResumeOnWeakEtag =
            "com.bbflight.background_downloader.config.allowResumeOnWeakEtag"
        const val keyConfigHoldingQueueActive =
            "com.bbflight.background_downloader.config.holdingQueueActive"
        const val keyConfigHoldingQueueMaxConcurrent =
            "com.bbflight.background_downloader.config.holdingQueueMaxConcurrent"
        const val keyConfigHoldingQueueMaxConcurrentByHost =
            "com.bbflight.background_downloader.config.holdingQueueMaxConcurrentByHost"
        const val keyConfigHoldingQueueMaxConcurrentByGroup =
            "com.bbflight.background_downloader.config.holdingQueueMaxConcurrentByGroup"

        var notificationButtonText =
            Collections.synchronizedMap(mutableMapOf<String, String>()) // for localization
        var firstBackgroundChannel: MethodChannel? = null
        val bgChannelByTaskId = ConcurrentHashMap<String, MethodChannel>()
        var requireWifi = RequireWiFi.asSetByTask // global setting
        val parallelDownloadTaskWorkers =
            Collections.synchronizedMap(HashMap<String, ParallelDownloadTaskRunner>())
        val notificationConfigJsonStrings =
            Collections.synchronizedMap(mutableMapOf<String, String>()) // by taskId
        var forceFailPostOnBackgroundChannel = false
        val remainingBytesToDownload =
            ConcurrentHashMap<String, Long>() // <taskId, size>
        var haveLoggedProxyMessage = false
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
            if (TaskCoordinator.hasResumeData(appContext, taskId)) {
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
            if (TaskCoordinator.hasResumeData(appContext, taskId)) {
                synchronized(canResumeLock) {
                    canResumeWaiters[taskId]?.remove(deferred)
                    if (canResumeWaiters[taskId]?.isEmpty() == true) {
                        canResumeWaiters.remove(taskId)
                    }
                }
                return true
            }
            val isActive = TaskCoordinator.isTaskActive(appContext, taskId)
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
                return if (shortCircuit) true else TaskCoordinator.hasResumeData(appContext, taskId)
            }
            return deferred.await()
        }

        internal suspend fun pauseSingleTask(context: Context, taskId: String): Boolean =
            TaskCoordinator.pause(context, taskId)

        internal suspend fun enqueueChunkTask(
            context: Context,
            chunkTask: Task,
            resumeData: ResumeData?
        ): Boolean = TaskCoordinator.submit(
            context = context,
            task = chunkTask,
            notificationConfigJsonString = null,
            resumeData = resumeData,
            bypassHoldingQueue = true,
            bypassGates = true,
            skipEnqueuedStatusUpdate = true
        )

        internal fun deleteTempFilesForResumeData(
            context: Context,
            task: Task,
            resumeData: ResumeData?
        ) {
            TaskCoordinator.deleteTempFilesForResumeData(context, task, resumeData)
        }

        /** True if task requires WiFi, based on global and task-specific settings */
        fun taskRequiresWifi(task: Task): Boolean {
            return (requireWifi == RequireWiFi.forAllTasks || (requireWifi == RequireWiFi.asSetByTask && task.requiresWiFi))
        }

        internal fun wifiNetworkRequest(): NetworkRequest =
            TransferDispatcher.wifiNetworkRequest()

        /** cancel tasks with [taskIds] and return true if successful */
        suspend fun cancelTasksWithIds(context: Context, taskIds: Iterable<String>): Boolean =
            TaskCoordinator.cancel(context, taskIds.toList())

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
            TaskCoordinator.reconcileRunningWithOs(applicationContext, startup = true)
            if (TaskCoordinator.isHoldingQueueActive(applicationContext)) {
                TaskCoordinator.advanceQueue(applicationContext)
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
                    "taskForId" -> methodTaskForId(call)
                    "pause" -> methodPause(call)
                    "pauseAll" -> methodPauseAll(call)
                    "updateNotification" -> methodUpdateNotification(call)
                    "moveToSharedStorage" -> methodMoveToSharedStorage(call)
                    "pathInSharedStorage" -> methodPathInSharedStorage(call)
                    "openFile" -> methodOpenFile(call)
                    "requireWiFi" -> methodRequireWiFi(call)
                    "getRequireWiFiSetting" -> methodGetRequireWiFiSetting()
                    // Native task_records storage (default Database backend on Android)
                    "taskRecordStore" -> methodTaskRecordStore(call)
                    "taskRecordGet" -> methodTaskRecordGet(call)
                    "taskRecordGetAll" -> methodTaskRecordGetAll(call)
                    "taskRecordDelete" -> methodTaskRecordDelete(call)
                    "taskRecordVersion" -> methodTaskRecordVersion()
                    "taskRecordSetMigrated" -> methodTaskRecordSetMigrated(call)
                    // Permissions
                    "permissionStatus" -> methodPermissionStatus(call)
                    "requestPermission" -> methodRequestPermission(call)
                    "shouldShowPermissionRationale" -> methodShouldShowPermissionRationale(call)
                    // internal use
                    "popStatusUpdates" -> methodPopStatusUpdates()
                    "popProgressUpdates" -> methodPopProgressUpdates()
                    "getTaskTimeout" -> methodGetTaskTimeout()
                    "registerCallbackDispatcher" -> methodRegisterCallbackDispatcher(call)
                    "registerLogicalTaskHandler" -> methodRegisterLogicalTaskHandler(call)
                    "unregisterLogicalTaskHandler" -> methodUnregisterLogicalTaskHandler(call)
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
                    "configAllowResumeOnWeakEtag" -> methodConfigAllowResumeOnWeakEtag(call)
                    "platformVersion" -> methodPlatformVersion()
                    "forceFailPostOnBackgroundChannel",
                    "testSuggestedFilename",
                    "testActiveNotifications",
                    "testCancelAllNotifications" -> {
                        if (!isDebuggableBuild()) {
                            result.notImplemented()
                            return@launch
                        }
                        when (call.method) {
                            "forceFailPostOnBackgroundChannel" ->
                                methodForceFailPostOnBackgroundChannel(call)

                            "testSuggestedFilename" -> methodTestSuggestedFilename(call)
                            "testActiveNotifications" -> methodTestActiveNotifications()
                            else -> methodTestCancelAllNotifications()
                        }
                    }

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
            TaskCoordinator.resume(
                context = applicationContext,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                plugin = this@BDPlugin
            )
        }

    private suspend fun enqueueValidatedTask(
        task: Task,
        notificationConfigJsonString: String?,
        resumeData: ResumeData?,
        isResume: Boolean
    ): Boolean = TaskCoordinator.submit(
        context = applicationContext,
        task = task,
        notificationConfigJsonString = notificationConfigJsonString,
        resumeData = resumeData,
        isResume = isResume,
        plugin = this@BDPlugin
    )

    private suspend fun methodTaskCanResume(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val taskJsonString = call.arguments as String
            val task = bdJson.decodeFromString<Task>(taskJsonString)
            awaitTaskCanResume(applicationContext, task)
        }

    private suspend fun methodPausedTasks(call: MethodCall): List<String> =
        withContext(defaultScope.coroutineContext) {
            val group = call.arguments as String?
            TaskCoordinator.pausedTasks(applicationContext, group)
                .map { bdJson.encodeToString(it) }
        }

    private suspend fun methodGetResumeData(call: MethodCall): String? =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as String
            TaskCoordinator.getResumeData(applicationContext, taskId)
                ?.let { bdJson.encodeToString(it) }
        }

    private suspend fun methodSetResumeData(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val raw = call.arguments as String
            val resumeData = bdJson.decodeFromString<ResumeData>(raw)
            TaskCoordinator.putResumeData(applicationContext, resumeData)
            true
        }

    private suspend fun methodRemoveResumeData(call: MethodCall): Any? =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as String?
            if (taskId == null) {
                TaskCoordinator.clearAllResumeData(applicationContext)
            } else {
                TaskCoordinator.deleteResumeData(applicationContext, taskId)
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
        val counter = TaskCoordinator.reset(applicationContext, group)
        Log.v(TAG, "methodReset removed $counter unfinished tasks in group $group")
        counter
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
            val result = TaskCoordinator.allTasks(applicationContext, group, includeWaitingToRetry)
                .map { bdJson.encodeToString(it) }
            Log.v(TAG, "Returning ${result.size} unfinished tasks in group $group")
            result
        }

    /**
     * Cancels ongoing tasks whose taskId is in the list provided with this call
     *
     * Returns true if all cancellations were successful
     */
    private suspend fun methodCancelTasksWithIds(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            @Suppress("UNCHECKED_CAST") val taskIds = call.arguments as List<String>
            TaskCoordinator.cancel(applicationContext, taskIds)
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
            TaskCoordinator.taskForId(applicationContext, taskId)?.let { bdJson.encodeToString(it) }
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
            val task = runCatching { bdJson.decodeFromString<Task>(taskJsonMapString) }.getOrNull()
                ?: return@withContext null
            val taskStatus = taskStatusOrdinal?.let { TaskStatus.entries.getOrNull(it) }
            if (taskStatus == null || taskStatus.isFinalState()) {
                TaskCoordinator.deletePausedAndResumeData(applicationContext, task.taskId)
            }
            NotificationService.updateNotificationForTask(
                context = applicationContext,
                task = task,
                notificationConfigJson = notificationConfigJsonString,
                taskStatus = taskStatus
            )
            null
        }


    /**
     * Returns a JSON String of a map of [Task] and [TaskStatus], keyed by taskId, stored
     * locally because they could not be delivered to the Dart side.
     * Local storage of this map is then cleared
     */
    private suspend fun methodPopStatusUpdates(): String {
        return withContext(defaultScope.coroutineContext) {
            val map = TaskStoreProvider.getInstance(applicationContext)
                .popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_STATUS)
            bdJson.encodeToString<Map<String, String>>(map)
        }
    }

    /**
     * Returns a JSON String of a map of [TaskProgressUpdate], keyed by taskId, that has been stored
     * locally because they could not be delivered to the Dart side.
     * Local storage of this map is then cleared
     */
    private suspend fun methodPopProgressUpdates(): String {
        return withContext(defaultScope.coroutineContext) {
            val map = TaskStoreProvider.getInstance(applicationContext)
                .popAllUndeliveredEvents(TaskStoreConstants.EVENT_TYPE_PROGRESS)
            bdJson.encodeToString<Map<String, String>>(map)
        }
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
        val args = call.arguments as? List<*> ?: throw MethodCallException(
            "INVALID_ARGUMENTS",
            "Expected list arguments for openFile",
            null
        )
        if (args.size < 3) {
            throw MethodCallException("INVALID_ARGUMENTS", "Expected 3 arguments for openFile", null)
        }
        val taskJsonMapString = args[0] as? String
        val task =
            if (taskJsonMapString != null) bdJson.decodeFromString<Task>(taskJsonMapString) else null
        val explicitFilePath = args[1] as? String
        val filePath = explicitFilePath ?: run {
            val t = task ?: return false
            if (t.isUriTask()) {
                val (_, uri) = UriUtils.unpack(t.filename)
                uri?.toString() ?: t.filePath(applicationContext)
            } else {
                t.filePath(applicationContext)
            }
        }
        val mimeType = args[2] as? String ?: getMimeType(filePath)
        val currentActivity = activity ?: return false
        return doOpenFile(currentActivity, filePath, mimeType, if (explicitFilePath == null) task else null)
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

    // Native task_records SQLite backing for Dart Database / NativePersistentStorage

    private suspend fun methodTaskRecordStore(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as? List<*>
            if (args == null || args.size < 7) {
                throw MethodCallException(
                    "INVALID_ARGUMENTS",
                    "Expected 7 arguments for taskRecordStore",
                    null
                )
            }
            val taskId = args[0] as? String
            val group = args[1] as? String
            val statusOrdinal = (args[2] as? Number)?.toInt()
            val progress = (args[3] as? Number)?.toDouble()
            val expectedFileSize = (args[4] as? Number)?.toLong()
            val creationTimeMs = (args[5] as? Number)?.toLong()
            val recordJson = args[6] as? String
            if (taskId == null || group == null || statusOrdinal == null || progress == null ||
                expectedFileSize == null || creationTimeMs == null || recordJson == null
            ) {
                throw MethodCallException(
                    "INVALID_ARGUMENTS",
                    "Invalid argument types for taskRecordStore",
                    null
                )
            }
            runCatching {
                TaskStoreProvider.getInstance(applicationContext).upsertTaskRecord(
                    StoredTaskRecordRow(
                        taskId = taskId,
                        group = group,
                        statusOrdinal = statusOrdinal,
                        progress = progress,
                        expectedFileSize = expectedFileSize,
                        creationTime = creationTimeMs,
                        recordJson = recordJson,
                        updatedAtMs = System.currentTimeMillis()
                    )
                )
            }.getOrElse { throw MethodCallException("SQLITE_ERROR", it.message, null) }
            true
        }

    private suspend fun methodTaskRecordGet(call: MethodCall): String? =
        withContext(defaultScope.coroutineContext) {
            val taskId = call.arguments as? String
                ?: throw MethodCallException("INVALID_ARGUMENTS", "Expected String taskId", null)
            TaskStoreProvider.getInstance(applicationContext).getTaskRecord(taskId)?.recordJson
        }

    private suspend fun methodTaskRecordGetAll(call: MethodCall): List<String> =
        withContext(defaultScope.coroutineContext) {
            val args = call.arguments as? List<*>
                ?: throw MethodCallException("INVALID_ARGUMENTS", "Expected list arguments", null)
            if (args.size < 2 || (args[0] != null && args[0] !is String) ||
                (args[1] != null && args[1] !is Number)
            ) {
                throw MethodCallException(
                    "INVALID_ARGUMENTS",
                    "Invalid arguments for taskRecordGetAll",
                    null
                )
            }
            val group = args[0] as String?
            val statusOrdinal = (args[1] as Number?)?.toInt()
            TaskStoreProvider.getInstance(applicationContext)
                .queryTaskRecords(group = group, statusOrdinal = statusOrdinal)
                .map { it.recordJson }
        }

    private suspend fun methodTaskRecordDelete(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val req = parseTaskRecordDeleteArgs(call.arguments)
                ?: throw MethodCallException(
                    "INVALID_ARGUMENTS",
                    "Invalid arguments for taskRecordDelete",
                    null
                )
            val store = TaskStoreProvider.getInstance(applicationContext)
            runCatching {
                when {
                    req.taskIds != null -> store.deleteTaskRecordsByIds(req.taskIds)
                    req.taskId != null -> store.deleteTaskRecord(req.taskId)
                    else -> store.deleteAllTaskRecords(group = req.group)
                }
            }.getOrElse { throw MethodCallException("SQLITE_ERROR", it.message, null) }
            true
        }

    private suspend fun methodTaskRecordVersion(): List<Any> =
        withContext(defaultScope.coroutineContext) {
            val migrated = TaskStoreProvider.getInstance(applicationContext)
                .getSetting(TaskStoreConstants.SETTING_MIGRATED_LOCALSTORE_TASK_RECORDS) == "1"
            listOf("NativeSqlite", 1, migrated)
        }

    private suspend fun methodTaskRecordSetMigrated(call: MethodCall): Boolean =
        withContext(defaultScope.coroutineContext) {
            val migrated = call.arguments as? Boolean
                ?: throw MethodCallException("INVALID_ARGUMENTS", "Expected Boolean argument", null)
            if (!migrated && !isDebuggableBuild()) {
                throw MethodCallException(
                    "notImplemented",
                    "Resetting migration flag is only supported in debug builds",
                    null
                )
            }
            val store = TaskStoreProvider.getInstance(applicationContext)
            runCatching {
                if (migrated) {
                    store.putSetting(
                        TaskStoreConstants.SETTING_MIGRATED_LOCALSTORE_TASK_RECORDS,
                        "1",
                        System.currentTimeMillis()
                    )
                } else {
                    store.deleteSetting(TaskStoreConstants.SETTING_MIGRATED_LOCALSTORE_TASK_RECORDS)
                }
            }.getOrElse { throw MethodCallException("SQLITE_ERROR", it.message, null) }
            true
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
            if (arguments.isEmpty()) {
                TaskCoordinator.configureHoldingQueue(applicationContext, active = false)
            } else {
                TaskCoordinator.configureHoldingQueue(
                    context = applicationContext,
                    active = true,
                    maxConcurrent = arguments[0] as Int,
                    maxConcurrentByHost = arguments[1] as Int,
                    maxConcurrentByGroup = arguments[2] as Int
                )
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
    private fun isDebuggableBuild(): Boolean =
        (applicationContext.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    private fun methodForceFailPostOnBackgroundChannel(call: MethodCall): Any? {
        forceFailPostOnBackgroundChannel = call.arguments as? Boolean
            ?: throw MethodCallException("INVALID_ARGUMENTS", "Expected Boolean argument", null)
        return null
    }

    /**
     * Tests the content-disposition and url translation
     *
     * For testing only
     *
     */
    private fun methodTestSuggestedFilename(call: MethodCall): String {
        val args = call.arguments as? List<*>
        val taskJsonMapString = args?.getOrNull(0) as? String
        val contentDisposition = args?.getOrNull(1) as? String
        if (taskJsonMapString == null || contentDisposition == null) {
            throw MethodCallException(
                "INVALID_ARGUMENTS",
                "Expected [String, String] arguments",
                null
            )
        }
        val task = bdJson.decodeFromString<Task>(taskJsonMapString)
        val h = if (contentDisposition.isNotEmpty()) mutableMapOf(
            "Content-Disposition" to mutableListOf(contentDisposition)
        ) else mutableMapOf("" to mutableListOf())
        val t = task.withSuggestedFilenameFromResponseHeaders(applicationContext, h)
        return t.filename
    }

    /**
     * Returns currently active OS notifications for this app (for testing only)
     */
    private fun methodTestActiveNotifications(): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return emptyList()
        }
        val manager =
            applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        return manager.activeNotifications.map { sbn ->
            val notification = sbn.notification
            val extras = notification.extras
            val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""
            val body = extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString() ?: ""
            val progress = extras?.getInt(Notification.EXTRA_PROGRESS, -1) ?: -1
            val progressMax = extras?.getInt(Notification.EXTRA_PROGRESS_MAX, -1) ?: -1
            val indeterminate =
                extras?.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE, false) ?: false
            val actions =
                notification.actions?.map { it.title?.toString() ?: "" } ?: emptyList<String>()
            val isForeground = (notification.flags and Notification.FLAG_FOREGROUND_SERVICE) != 0
            mapOf(
                "id" to sbn.id,
                "title" to title,
                "body" to body,
                "progress" to progress,
                "progressMax" to progressMax,
                "indeterminate" to indeterminate,
                "actions" to actions,
                "isForeground" to isForeground
            )
        }
    }

    /**
     * Cancels all active OS notifications and clears notification service state (for testing only)
     */
    private suspend fun methodTestCancelAllNotifications(): Any? {
        NotificationService.clearAllForTesting(applicationContext)
        return null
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

    /**
     * Store the allowResumeOnWeakEtag config in shared preferences
     */
    private suspend fun methodConfigAllowResumeOnWeakEtag(call: MethodCall): Any? {
        withContext(defaultScope.coroutineContext) {
            updateSharedPreferences(keyConfigAllowResumeOnWeakEtag, call.arguments as Int?)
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
