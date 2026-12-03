package com.bbflight.background_downloader

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.preference.PreferenceManager
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.FlutterCallbackInformation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.encodeToString
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger


class Callbacks {
    private class EngineSlot(private val registerPlugins: Boolean) {
        private val engineMutex = Mutex()
        private var callbackFlutterEngine: FlutterEngine? = null
        private var callbackMethodChannel: MethodChannel? = null
        private val activeCallbackCount = AtomicInteger(0)
        private var idleDestroyJob: Job? = null

        private fun destroyEngineOnMainThread(engine: FlutterEngine?, channel: MethodChannel?) {
            if (engine == null && channel == null) return
            Handler(Looper.getMainLooper()).post {
                try {
                    channel?.setMethodCallHandler(null)
                } catch (_: Exception) {
                }
                try {
                    engine?.destroy()
                } catch (_: Exception) {
                }
            }
        }

        private fun scheduleIdleDestroy() {
            idleDestroyJob?.cancel()
            idleDestroyJob = callbackScope.launch {
                delay(ENGINE_IDLE_DESTROY_DELAY_MS)
                engineMutex.withLock {
                    if (activeCallbackCount.get() == 0 && callbackFlutterEngine != null) {
                        val engineToDestroy = callbackFlutterEngine
                        val channelToClear = callbackMethodChannel
                        callbackFlutterEngine = null
                        callbackMethodChannel = null
                        Log.d(TAG, "Destroying idle callback FlutterEngine (registerPlugins=$registerPlugins)")
                        destroyEngineOnMainThread(engineToDestroy, channelToClear)
                    }
                }
            }
        }

        suspend fun releaseMethodChannel() {
            val remaining = activeCallbackCount.decrementAndGet()
            if (remaining <= 0) {
                activeCallbackCount.compareAndSet(remaining, 0)
                engineMutex.withLock {
                    if (activeCallbackCount.get() == 0 && callbackFlutterEngine != null) {
                        scheduleIdleDestroy()
                    }
                }
            }
        }

        suspend fun acquireMethodChannel(context: Context): MethodChannel? {
            val appContext = context.applicationContext ?: context
            val rawHandle = withContext(Dispatchers.IO) {
                PreferenceManager.getDefaultSharedPreferences(appContext)
                    .getLong(BDPlugin.keyCallbackDispatcherRawHandle, -1L)
            }
            if (rawHandle == -1L) {
                Log.w(TAG, "acquireMethodChannel without registered callbackDispatcherRawHandle")
                return null
            }
            engineMutex.withLock {
                idleDestroyJob?.cancel()
                idleDestroyJob = null
                if (callbackMethodChannel != null && callbackFlutterEngine != null) {
                    activeCallbackCount.incrementAndGet()
                    return callbackMethodChannel
                }
                val initCompleter = CompletableDeferred<Pair<FlutterEngine, MethodChannel>?>()
                val readyCompleter = CompletableDeferred<Unit>()
                val initAbandoned = AtomicBoolean(false)
                Handler(Looper.getMainLooper()).post {
                    var engine: FlutterEngine? = null
                    var channel: MethodChannel? = null
                    try {
                        BDPlugin.isCreatingHeadlessCallbackEngine.set(true)
                        try {
                            engine = FlutterEngine(appContext, null, registerPlugins)
                        } finally {
                            BDPlugin.isCreatingHeadlessCallbackEngine.set(false)
                        }
                        val callbackDispatcherCallback =
                            FlutterCallbackInformation.lookupCallbackInformation(rawHandle)
                        if (callbackDispatcherCallback == null) {
                            Log.w(TAG, "invokeCallback failed to find callbackDispatcher")
                            try {
                                engine.destroy()
                            } catch (_: Exception) {
                            }
                            initCompleter.complete(null)
                            return@post
                        }
                        channel = MethodChannel(
                            engine.dartExecutor.binaryMessenger,
                            "com.bbflight.background_downloader.callbacks"
                        )
                        channel.setMethodCallHandler { call, result ->
                            if (call.method == "callbackDispatcherReady") {
                                readyCompleter.complete(Unit)
                                result.success(null)
                            } else {
                                result.notImplemented()
                            }
                        }
                        val appBundlePath: String =
                            FlutterInjector.instance().flutterLoader().findAppBundlePath()
                        engine.dartExecutor.executeDartCallback(
                            DartExecutor.DartCallback(
                                appContext.assets,
                                appBundlePath,
                                callbackDispatcherCallback
                            )
                        )
                        if (initAbandoned.get()) {
                            channel.setMethodCallHandler(null)
                            engine.destroy()
                            initCompleter.complete(null)
                        } else {
                            initCompleter.complete(engine to channel)
                        }
                    } catch (e: Exception) {
                        Log.e(TAG, "Error creating MethodChannel", e)
                        try {
                            channel?.setMethodCallHandler(null)
                            engine?.destroy()
                        } catch (_: Exception) {
                        }
                        initCompleter.complete(null)
                    }
                }
                var createdPair: Pair<FlutterEngine, MethodChannel>? = null
                try {
                    createdPair = withTimeoutOrNull(DISPATCHER_INIT_TIMEOUT_MS) {
                        initCompleter.await()
                    }
                    if (createdPair == null) {
                        initAbandoned.set(true)
                        Log.w(TAG, "Timed out or failed initializing callback FlutterEngine")
                        return null
                    }
                    val ready = withTimeoutOrNull(DISPATCHER_INIT_TIMEOUT_MS) {
                        readyCompleter.await()
                    }
                    if (ready == null) {
                        Log.w(TAG, "Timed out waiting for callbackDispatcherReady")
                        destroyEngineOnMainThread(createdPair.first, createdPair.second)
                        return null
                    }
                    callbackFlutterEngine = createdPair.first
                    callbackMethodChannel = createdPair.second
                    activeCallbackCount.incrementAndGet()
                    return createdPair.second
                } catch (e: CancellationException) {
                    initAbandoned.set(true)
                    createdPair?.let { (eng, ch) ->
                        destroyEngineOnMainThread(eng, ch)
                    }
                    throw e
                }
            }
        }
    }

    companion object {
        const val TAG = "Callbacks"
        private const val DISPATCHER_INIT_TIMEOUT_MS = 15_000L
        private const val CALLBACK_TIMEOUT_MS = 60_000L
        private const val FINISHED_CALLBACK_TIMEOUT_MS = 30_000L
        private const val ENGINE_IDLE_DESTROY_DELAY_MS = 30_000L

        private val callbackScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        private val lightweightSlot = EngineSlot(registerPlugins = false)
        private val pluginsSlot = EngineSlot(registerPlugins = true)

        private fun slotFor(registerPlugins: Boolean): EngineSlot =
            if (registerPlugins) pluginsSlot else lightweightSlot

        /**
         * Invokes a callback method on the Flutter side using the specified method channel.
         */
        private suspend fun invokeCallback(
            context: Context,
            methodName: String,
            task: Task? = null,
            statusUpdate: TaskStatusUpdate? = null,
            timeoutMs: Long = CALLBACK_TIMEOUT_MS,
        ): Any? {
            val slot = slotFor(registerPlugins = false)
            val methodChannel = slot.acquireMethodChannel(context) ?: return null
            try {
                val arg = if (task != null) {
                    bdJson.encodeToString(task)
                } else {
                    bdJson.encodeToString(statusUpdate)
                }
                val taskIdForLog = task?.taskId ?: statusUpdate?.task?.taskId
                val resultingObjectAsJsonStringCompleter = CompletableDeferred<String?>()
                Handler(Looper.getMainLooper()).post {
                    try {
                        Log.i(TAG, "Invoking $methodName for taskId $taskIdForLog")
                        methodChannel.invokeMethod(
                            methodName,
                            arg,
                            FlutterResultHandler(resultingObjectAsJsonStringCompleter)
                        )
                    } catch (e: Exception) {
                        Log.e(TAG, "Error posting $methodName to MethodChannel", e)
                        resultingObjectAsJsonStringCompleter.complete(null)
                    }
                }
                val objectAsJsonString = withTimeoutOrNull(timeoutMs) {
                    resultingObjectAsJsonStringCompleter.await()
                }
                if (objectAsJsonString == null) {
                    if (!resultingObjectAsJsonStringCompleter.isCompleted) {
                        Log.w(TAG, "Timed out waiting for $methodName for taskId $taskIdForLog")
                    }
                    return null
                }
                return when (methodName) {
                    "beforeTaskStartCallback" -> bdJson.decodeFromString<TaskStatusUpdate>(
                        objectAsJsonString
                    )
                    "onTaskFinishedCallback" -> null
                    else -> bdJson.decodeFromString<Task>(objectAsJsonString)
                }
            } finally {
                slot.releaseMethodChannel()
            }
        }

        /**
         * Invokes `onLogicalTaskEvent` on the Dart callback dispatcher and returns the raw
         * JSON response string, or null on timeout/failure.
         */
        suspend fun invokeLogicalTaskEvent(
            context: Context,
            eventJson: String,
            registerPlugins: Boolean = false,
            timeoutMs: Long = CALLBACK_TIMEOUT_MS
        ): String? {
            val slot = slotFor(registerPlugins = registerPlugins)
            val methodChannel = slot.acquireMethodChannel(context) ?: return null
            try {
                val responseCompleter = CompletableDeferred<String?>()
                Handler(Looper.getMainLooper()).post {
                    try {
                        methodChannel.invokeMethod(
                            "onLogicalTaskEvent",
                            eventJson,
                            FlutterResultHandler(responseCompleter)
                        )
                    } catch (e: Exception) {
                        Log.e(TAG, "Error posting onLogicalTaskEvent to MethodChannel", e)
                        responseCompleter.complete(null)
                    }
                }
                val responseJson = withTimeoutOrNull(timeoutMs) {
                    responseCompleter.await()
                }
                if (responseJson == null && !responseCompleter.isCompleted) {
                    Log.w(TAG, "Timed out waiting for onLogicalTaskEvent")
                }
                return responseJson
            } finally {
                slot.releaseMethodChannel()
            }
        }

        /**
         * Invoke the beforeTaskStartCallback and return the result
         */
        suspend fun invokeBeforeTaskStartCallback(context: Context, task: Task): TaskStatusUpdate? {
            try {
                return invokeCallback(
                    context,
                    "beforeTaskStartCallback",
                    task = task
                ) as TaskStatusUpdate?
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "Error in invokeBeforeTaskStartCallback", e)
            }
            return null
        }

        /**
         * Invoke the onTaskStartCallback and return the result
         */
        suspend fun invokeOnTaskStartCallback(context: Context, task: Task): Task? {
            try {
                return invokeCallback(context, "onTaskStartCallback", task = task) as Task?
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "Error in invokeOnTaskStartCallback", e)
            }
            return null
        }

        /**
         * Invoke the invokeOnAuthCallback and return the result
         */
        suspend fun invokeOnAuthCallback(context: Context, task: Task): Task? {
            try {
                return invokeCallback(context, "onAuthCallback", task = task) as Task?
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "Error in invokeOnAuthCallback", e)
            }
            return null
        }

        /**
         * Invoke the onTaskFinishedCallback
         */
        suspend fun invokeOnTaskFinishedCallback(context: Context, statusUpdate: TaskStatusUpdate) {
            try {
                invokeCallback(
                    context,
                    "onTaskFinishedCallback",
                    statusUpdate = statusUpdate,
                    timeoutMs = FINISHED_CALLBACK_TIMEOUT_MS
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.e(TAG, "Error in invokeOnTaskFinishedCallback", e)
            }
        }
    }
}
