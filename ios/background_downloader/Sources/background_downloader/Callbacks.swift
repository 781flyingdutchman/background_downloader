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

    private final class HeadlessSlot {
        let registerPlugins: Bool
        var engine: FlutterEngine?
        var channel: FlutterMethodChannel?
        var channelReady = false
        var starting = false
        var readyWaiters: [ChannelWaiter] = []
        var activeCallbacks = 0
        var idleDestroyTask: _Concurrency.Task<Void, Never>?

        init(registerPlugins: Bool) {
            self.registerPlugins = registerPlugins
        }
    }

    private var mainChannel: FlutterMethodChannel?
    private var mainChannelReady = false
    private var mainReadyWaiters: [BoolWaiter] = []

    private let lightweightSlot = HeadlessSlot(registerPlugins: false)
    private let pluginSlot = HeadlessSlot(registerPlugins: true)

    private init() {}

    private func slot(for registerPlugins: Bool) -> HeadlessSlot {
        registerPlugins ? pluginSlot : lightweightSlot
    }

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

    private func startOrAwaitHeadlessEngine(registerPlugins: Bool) async -> FlutterMethodChannel? {
        let slot = slot(for: registerPlugins)
        if slot.starting {
            return await waitForHeadlessReady(slot: slot)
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
        slot.starting = true
        slot.channelReady = false
        let engineName = registerPlugins
            ? "com.bbflight.background_downloader.callbacks.plugins"
            : "com.bbflight.background_downloader.callbacks"
        let engine = FlutterEngine(name: engineName, project: nil, allowHeadlessExecution: true)
        let channel = FlutterMethodChannel(name: CallbackManager.channelName, binaryMessenger: engine.binaryMessenger)
        slot.engine = engine
        slot.channel = channel
        channel.setMethodCallHandler { [weak self] call, result in
            if call.method == "callbackDispatcherReady" {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.completeHeadlessStart(slot: slot, success: true)
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.completeHeadlessStart(slot: slot, success: true)
                        }
                    }
                }
                result(nil)
            } else {
                result(FlutterMethodNotImplemented)
            }
        }
        if registerPlugins {
            if let registrant = BDPlugin.flutterPluginRegistrantCallback {
                BDPlugin.isRegisteringHeadlessCallbackEngine = true
                defer { BDPlugin.isRegisteringHeadlessCallbackEngine = false }
                registrant(engine)
            } else {
                os_log("registerPlugins=true requested for headless callback engine, but BDPlugin.setPluginRegistrantCallback has not been set", log: log, type: .info)
            }
        }
        let started = engine.run(withEntrypoint: callbackInfo.callbackName, libraryURI: callbackInfo.callbackLibraryPath)
        guard started else {
            os_log("Failed to run headless callback FlutterEngine", log: log, type: .error)
            completeHeadlessStart(slot: slot, success: false)
            return nil
        }
        _Concurrency.Task { [weak self] in
            try? await _Concurrency.Task.sleep(nanoseconds: CallbackManager.headlessInitTimeoutNs)
            guard let self, slot.starting else { return }
            os_log("Timed out waiting for headless callbackDispatcherReady", log: log, type: .error)
            self.completeHeadlessStart(slot: slot, success: false)
        }
        return await waitForHeadlessReady(slot: slot)
    }

    private func waitForHeadlessReady(slot: HeadlessSlot) async -> FlutterMethodChannel? {
        if slot.channelReady, let ch = slot.channel {
            return ch
        }
        if !slot.starting {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let waiter = ChannelWaiter(continuation)
            slot.readyWaiters.append(waiter)
        }
    }

    private func completeHeadlessStart(slot: HeadlessSlot, success: Bool) {
        slot.starting = false
        let resolvedChannel: FlutterMethodChannel?
        if success, let ch = slot.channel {
            slot.channelReady = true
            resolvedChannel = ch
        } else {
            slot.channelReady = false
            slot.channel?.setMethodCallHandler(nil)
            slot.engine?.destroyContext()
            slot.channel = nil
            slot.engine = nil
            resolvedChannel = nil
        }
        let waiters = slot.readyWaiters
        slot.readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(resolvedChannel)
        }
    }

    private func acquireChannel(registerPlugins: Bool = false) async -> (channel: FlutterMethodChannel, slot: HeadlessSlot?)? {
        if mainChannelReady, let ch = mainChannel {
            return (ch, nil)
        }
        if mainChannel != nil {
            if await waitForMainChannelReady(), let ch = mainChannel {
                return (ch, nil)
            }
        }
        let slot = slot(for: registerPlugins)
        slot.idleDestroyTask?.cancel()
        slot.idleDestroyTask = nil
        if slot.channelReady, let ch = slot.channel {
            slot.activeCallbacks += 1
            return (ch, slot)
        }
        if let ch = await startOrAwaitHeadlessEngine(registerPlugins: registerPlugins) {
            slot.idleDestroyTask?.cancel()
            slot.idleDestroyTask = nil
            slot.activeCallbacks += 1
            return (ch, slot)
        }
        return nil
    }

    private func releaseChannel(slot: HeadlessSlot?) {
        guard let slot else { return }
        slot.activeCallbacks = max(0, slot.activeCallbacks - 1)
        guard slot.activeCallbacks == 0 else { return }
        slot.idleDestroyTask?.cancel()
        slot.idleDestroyTask = _Concurrency.Task { [weak self] in
            try? await _Concurrency.Task.sleep(nanoseconds: CallbackManager.idleDestroyDelayNs)
            guard !_Concurrency.Task.isCancelled, self != nil else { return }
            guard slot.activeCallbacks == 0, !slot.starting else { return }
            os_log("Destroying idle headless callback FlutterEngine (registerPlugins=%@)", log: log, type: .debug, slot.registerPlugins ? "true" : "false")
            slot.channelReady = false
            slot.channel?.setMethodCallHandler(nil)
            slot.engine?.destroyContext()
            slot.channel = nil
            slot.engine = nil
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
        guard let (channel, slot) = await acquireChannel() else {
            os_log("Could not invoke %{public}@ for taskId %@: callback channel unavailable", log: log, type: .error, methodName, task.taskId)
            return nil
        }
        defer { releaseChannel(slot: slot) }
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
        guard let (channel, slot) = await acquireChannel() else {
            os_log("Could not invoke onTaskFinishedCallback: callback channel unavailable", log: log, type: .error)
            return false
        }
        defer { releaseChannel(slot: slot) }
        os_log("Invoking onTaskFinishedCallback for taskId %@", log: log, type: .info, taskStatusUpdate.task.taskId)
        let (handled, _) = await invokeMethodWithTimeout(channel: channel, methodName: "onTaskFinishedCallback", arguments: jsonArg)
        return handled
    }

    func invokeLogicalTaskEvent(eventJson: String, registerPlugins: Bool) async -> String? {
        guard let (channel, slot) = await acquireChannel(registerPlugins: registerPlugins) else {
            os_log("Could not invoke onLogicalTaskEvent: callback channel unavailable", log: log, type: .error)
            return nil
        }
        defer { releaseChannel(slot: slot) }
        let (handled, result) = await invokeMethodWithTimeout(channel: channel, methodName: "onLogicalTaskEvent", arguments: eventJson)
        guard handled else { return nil }
        return result as? String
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

/// Invoke a LogicalTask lifecycle event on Dart and return the serialized LogicalTaskResponse JSON string or nil
func invokeLogicalTaskEvent(eventJson: String, registerPlugins: Bool) async -> String? {
    return await CallbackManager.shared.invokeLogicalTaskEvent(eventJson: eventJson, registerPlugins: registerPlugins)
}
