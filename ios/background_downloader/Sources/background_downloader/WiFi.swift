//
//  WiFi.swift
//  background_downloader
//
//  Created by Bram on 1/19/24.
//

import Foundation
import os.log

/// WiFi requirement modes at the application level
enum RequireWiFi: Int {
    case
    asSetByTask,
    forAllTasks,
    forNoTasks
}

/// Serializes global `requireWiFi` changes so rapid successive toggles execute strictly in order.
private actor WiFiChangeSerialExecutor {
    private var tail: _Concurrency.Task<Void, Never>? = nil

    func submit(
        requireWiFi: RequireWiFi,
        rescheduleRunningTasks: Bool,
        alsoRestartUploads: Bool
    ) {
        let previous = tail
        let next = _Concurrency.Task {
            _ = await previous?.value
            await TaskCoordinator.shared.reconcileWiFiChange(
                requireWiFi: requireWiFi,
                rescheduleRunningTasks: rescheduleRunningTasks,
                alsoRestartUploads: alsoRestartUploads
            )
        }
        tail = next
    }
}

/// Manages changes to WiFi requirement, by delegating reconciliation to `TaskCoordinator`.
class WiFiQueue {
    static let shared = WiFiQueue()
    private let executor = WiFiChangeSerialExecutor()

    private init() {}

    func requireWiFiChange(requireWiFi: RequireWiFi, rescheduleRunningTasks: Bool, alsoRestartUploads: Bool) {
        _Concurrency.Task {
            await executor.submit(
                requireWiFi: requireWiFi,
                rescheduleRunningTasks: rescheduleRunningTasks,
                alsoRestartUploads: alsoRestartUploads
            )
        }
    }
}
