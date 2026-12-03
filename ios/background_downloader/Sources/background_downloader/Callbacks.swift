//
//  Callbacks.swift
//  background_downloader
//
//  Created by Bram on 10/26/24.
//

import Foundation
import Flutter
import os.log

import UIKit

@MainActor
final class CallbackManager {
    static let shared = CallbackManager()

    private static let channelName = "com.bbflight.background_downloader.callbacks"
    private static let mainReadyWaitTimeoutNs: UInt64 = 500_000_000 // 0.5s
    private static let headlessInitTimeoutNs: UInt64 = 15_000_000_000 // 15s
    private static let callbackTimeoutNs: UInt64 = 25_000_000_000 // 25s
    private static let idleDestroyDelayNs: UInt64 = 10_000_000_000 // 10s

    private final class BoolWaiter {
        var resumed = false
        let continuation: CheckedContinuation<Bool, Never>
        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }
        func resume(_ value: Bool) {
            guard !resumed else { return }
            resumed = true
            continuation.resume(returning: value)
        }
    }

    private final class ChannelWaiter {
        var resumed = false
        let continuation: CheckedContinuation<FlutterMethodChannel?, Never>
        init(_ continuation: CheckedContinuation<FlutterMethodChannel?, Never>) {
            self.continuation = continuation
        }
        func resume(_ value: FlutterMethodChannel?) {
            guard !resumed else { return }
            resumed = true
            continuation.resume(returning: value)
        }
    }

    private var mainChannel: FlutterMethodChannel?
    private var mainChannelReady = false
    private var mainReadyWaiters: [BoolWaiter] = []

    private var headlessEngine: FlutterEngine?
    private var headlessChannel: FlutterMethodChannel?
    private var headlessChannelReady = false
    private var headlessStarting = false
    private var headlessReadyWaiters: [ChannelWaiter] = []
    private var activeHeadlessCallbacks = 0
    private var idleDestroyTask: _Concurrency.Task<Void, Never>?

    private init() {}

    func registerMainChannel(_ channel: FlutterMethodChannel) {
        mainChannel = channel
        mainChannelReady = false
        channel.setMethodCallHandler { [weak self] call, result in
            if call.method == "callbackDispatcherReady" {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.markMainChannelReady()
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.markMainChannelReady()
                        }
                    }
                }
                result(nil)
            } else {
                result(FlutterMethodNotImplemented)
            }
        }
    }

    func unregisterMainChannel() {
        mainChannel?.setMethodCallHandler(nil)
        mainChannel = nil
        mainChannelReady = false
        let waiters = mainReadyWaiters
        mainReadyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(false)
        }
    }

    private func markMainChannelReady() {
        mainChannelReady = true
        let waiters = mainReadyWaiters
        mainReadyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(true)
        }
    }

    private func waitForMainChannelReady() async -> Bool {
        if mainChannelReady {
            return true
        }
        guard mainChannel != nil else {
            return false
        }
        return await withCheckedContinuation { continuation in
            let waiter = BoolWaiter(continuation)
            mainReadyWaiters.append(waiter)
            _Concurrency.Task { [weak self] in
                try? await _Concurrency.Task.sleep(nanoseconds: CallbackManager.mainReadyWaitTimeoutNs)
                guard let self else {
                    waiter.resume(false)
                    return
                }
                self.mainReadyWaiters.removeAll { $0 === waiter }
                waiter.resume(self.mainChannelReady)
            }
        }
    }

    private func startOrAwaitHeadlessEngine() async -> FlutterMethodChannel? {
        if headlessStarting {
            return await waitForHeadlessReady()
        }
        let rawHandle = (UserDefaults.standard.object(forKey: BDPlugin.keyCallbackDispatcherRawHandle) as? NSNumber)?.int64Value ?? 0
        guard rawHandle != 0 else {
            os_log("Could not start headless callback engine: callbackDispatcherRawHandle not registered", log: log, type: .error)
            return nil
        }
        guard let callbackInfo = FlutterCallbackCache.lookupCallbackInformation(rawHandle) else {
            os_log("Could not find callback information for handle %lld", log: log, type: .error, rawHandle)
            return nil
        }
        headlessStarting = true
        headlessChannelReady = false
        let engine = FlutterEngine(name: "com.bbflight.background_downloader.callbacks", project: nil, allowHeadlessExecution: true)
        let channel = FlutterMethodChannel(name: CallbackManager.channelName, binaryMessenger: engine.binaryMessenger)
        headlessEngine = engine
        headlessChannel = channel
        channel.setMethodCallHandler { [weak self] call, result in
            if call.method == "callbackDispatcherReady" {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.completeHeadlessStart(success: true)
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.completeHeadlessStart(success: true)
                        }
                    }
                }
                result(nil)
            } else {
                result(FlutterMethodNotImplemented)
            }
        }
        let started = engine.run(withEntrypoint: callbackInfo.callbackName, libraryURI: callbackInfo.callbackLibraryPath)
        guard started else {
            os_log("Failed to run headless callback FlutterEngine", log: log, type: .error)
            completeHeadlessStart(success: false)
            return nil
        }
        _Concurrency.Task { [weak self] in
            try? await _Concurrency.Task.sleep(nanoseconds: CallbackManager.headlessInitTimeoutNs)
            guard let self, self.headlessStarting else { return }
            os_log("Timed out waiting for headless callbackDispatcherReady", log: log, type: .error)
            self.completeHeadlessStart(success: false)
        }
        return await waitForHeadlessReady()
    }

    private func waitForHeadlessReady() async -> FlutterMethodChannel? {
        if headlessChannelReady, let ch = headlessChannel {
            return ch
        }
        if !headlessStarting {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let waiter = ChannelWaiter(continuation)
            headlessReadyWaiters.append(waiter)
        }
    }

    private func completeHeadlessStart(success: Bool) {
        headlessStarting = false
        let resolvedChannel: FlutterMethodChannel?
        if success, let ch = headlessChannel {
            headlessChannelReady = true
            resolvedChannel = ch
        } else {
            headlessChannelReady = false
            headlessChannel?.setMethodCallHandler(nil)
            headlessEngine?.destroyContext()
            headlessChannel = nil
            headlessEngine = nil
            resolvedChannel = nil
        }
        let waiters = headlessReadyWaiters
        headlessReadyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(resolvedChannel)
        }
    }

    private func acquireChannel() async -> (channel: FlutterMethodChannel, isHeadless: Bool)? {
        if mainChannelReady, let ch = mainChannel {
            return (ch, false)
        }
        if mainChannel != nil {
            if await waitForMainChannelReady(), let ch = mainChannel {
                return (ch, false)
            }
        }
        idleDestroyTask?.cancel()
        idleDestroyTask = nil
        if headlessChannelReady, let ch = headlessChannel {
            activeHeadlessCallbacks += 1
            return (ch, true)
        }
        if let ch = await startOrAwaitHeadlessEngine() {
            idleDestroyTask?.cancel()
            idleDestroyTask = nil
            activeHeadlessCallbacks += 1
            return (ch, true)
        }
        return nil
    }

    private func releaseChannel(isHeadless: Bool) {
        guard isHeadless else { return }
        activeHeadlessCallbacks = max(0, activeHeadlessCallbacks - 1)
        guard activeHeadlessCallbacks == 0 else { return }
        idleDestroyTask?.cancel()
        idleDestroyTask = _Concurrency.Task { [weak self] in
            try? await _Concurrency.Task.sleep(nanoseconds: CallbackManager.idleDestroyDelayNs)
            guard !_Concurrency.Task.isCancelled, let self else { return }
            guard self.activeHeadlessCallbacks == 0, !self.headlessStarting else { return }
            os_log("Destroying idle headless callback FlutterEngine", log: log, type: .debug)
            self.headlessChannelReady = false
            self.headlessChannel?.setMethodCallHandler(nil)
            self.headlessEngine?.destroyContext()
            self.headlessChannel = nil
            self.headlessEngine = nil
        }
    }

    private func invokeMethodWithTimeout(
        channel: FlutterMethodChannel,
        methodName: String,
        arguments: String
    ) async -> (handled: Bool, result: Any?) {
        return await withCheckedContinuation { continuation in
            var completed = false
            let timeoutTask = _Concurrency.Task { @MainActor in
                try? await _Concurrency.Task.sleep(nanoseconds: CallbackManager.callbackTimeoutNs)
                guard !completed else { return }
                completed = true
                os_log("Timed out invoking %{public}@", log: log, type: .error, methodName)
                continuation.resume(returning: (false, nil))
            }
            channel.invokeMethod(methodName, arguments: arguments) { result in
                let handleResult = {
                    guard !completed else { return }
                    completed = true
                    timeoutTask.cancel()
                    if (result as AnyObject) === (FlutterMethodNotImplemented as AnyObject) {
                        os_log("Method %{public}@ not implemented on Dart callback channel", log: log, type: .error, methodName)
                        continuation.resume(returning: (false, nil))
                        return
                    }
                    if let error = result as? FlutterError {
                        os_log("Error invoking %{public}@: %@", log: log, type: .error, methodName, error.message ?? "nil")
                        continuation.resume(returning: (false, nil))
                        return
                    }
                    continuation.resume(returning: (true, result))
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { handleResult() }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { handleResult() }
                    }
                }
            }
        }
    }

    func invokeTaskCallback(withMethod methodName: String, forTask task: Task) async -> Any? {
        guard let jsonArg = jsonStringFor(task: task) else {
            os_log("Could not serialize task %@ for %{public}@", log: log, type: .error, task.taskId, methodName)
            return nil
        }
        guard let (channel, isHeadless) = await acquireChannel() else {
            os_log("Could not invoke %{public}@ for taskId %@: callback channel unavailable", log: log, type: .error, methodName, task.taskId)
            return nil
        }
        defer { releaseChannel(isHeadless: isHeadless) }
        os_log("Invoking %{public}@ for taskId %@", log: log, type: .info, methodName, task.taskId)
        let (handled, result) = await invokeMethodWithTimeout(channel: channel, methodName: methodName, arguments: jsonArg)
        guard handled, let jsonString = result as? String, let data = jsonString.data(using: .utf8) else {
            return nil
        }
        if methodName == "beforeTaskStartCallback" {
            return try? JSONDecoder().decode(TaskStatusUpdate.self, from: data)
        } else {
            return taskFrom(jsonString: jsonString)
        }
    }

    func invokeFinishedCallback(taskStatusUpdate: TaskStatusUpdate) async -> Bool {
        guard let jsonArg = jsonStringFor(taskStatusUpdate: taskStatusUpdate) else {
            os_log("Could not serialize statusUpdate for onTaskFinishedCallback", log: log, type: .error)
            return false
        }
        guard let (channel, isHeadless) = await acquireChannel() else {
            os_log("Could not invoke onTaskFinishedCallback: callback channel unavailable", log: log, type: .error)
            return false
        }
        defer { releaseChannel(isHeadless: isHeadless) }
        os_log("Invoking onTaskFinishedCallback for taskId %@", log: log, type: .info, taskStatusUpdate.task.taskId)
        let (handled, _) = await invokeMethodWithTimeout(channel: channel, methodName: "onTaskFinishedCallback", arguments: jsonArg)
        return handled
    }
}

/// Invoke the beforeTaskStartCallback in Dart (via the method channel) and return the returned TaskStatusUpdate value or nil
func invokeBeforeTaskStartCallback(task: Task) async -> TaskStatusUpdate? {
    return await CallbackManager.shared.invokeTaskCallback(withMethod: "beforeTaskStartCallback", forTask: task) as? TaskStatusUpdate
}

/// Invoke the onTaskStartCallback in Dart (via the method channel) and return the returned Task value or nil
func invokeOnTaskStartCallback(task: Task) async -> Task? {
    return await CallbackManager.shared.invokeTaskCallback(withMethod: "onTaskStartCallback", forTask: task) as? Task
}

/// Invoke the onAuthCallback in Dart (via the method channel) and return the returned Task value or nil
func invokeOnAuthCallback(task: Task) async -> Task? {
    return await CallbackManager.shared.invokeTaskCallback(withMethod: "onAuthCallback", forTask: task) as? Task
}

/// Invoke the onTaskFinishedCallback in Dart (via the method channel) and return true if successful
func invokeOnTaskFinishedCallback(taskStatusUpdate: TaskStatusUpdate) async -> Bool {
    return await CallbackManager.shared.invokeFinishedCallback(taskStatusUpdate: taskStatusUpdate)
}
