//
//  SlotScheduler.swift
//  background_downloader
//
//  Pure FIFO-per-priority holding-queue slot scheduler on iOS.
//

import Foundation

// MARK: - SlotScheduler (Pure)

struct HoldingQueueConfig: Equatable {
    var isActive: Bool
    var maxConcurrent: Int
    var maxConcurrentByHost: Int
    var maxConcurrentByGroup: Int

    static let inactive = HoldingQueueConfig(
        isActive: false,
        maxConcurrent: 1_000_000,
        maxConcurrentByHost: 1_000_000,
        maxConcurrentByGroup: 1_000_000
    )

    static func loadFromUserDefaults(_ defaults: UserDefaults = .standard) -> HoldingQueueConfig {
        guard defaults.bool(forKey: BDPlugin.keyConfigHoldingQueueActive) else {
            return .inactive
        }
        return HoldingQueueConfig(
            isActive: true,
            maxConcurrent: defaults.object(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent) as? Int ?? 1_000_000,
            maxConcurrentByHost: defaults.object(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost) as? Int ?? 1_000_000,
            maxConcurrentByGroup: defaults.object(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup) as? Int ?? 1_000_000
        )
    }

    func saveToUserDefaults(_ defaults: UserDefaults = .standard) {
        if isActive {
            defaults.set(true, forKey: BDPlugin.keyConfigHoldingQueueActive)
            defaults.set(maxConcurrent, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent)
            defaults.set(maxConcurrentByHost, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
            defaults.set(maxConcurrentByGroup, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
        } else {
            defaults.set(false, forKey: BDPlugin.keyConfigHoldingQueueActive)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
        }
    }
}

enum SlotScheduler {
    /// Selects task IDs from [queued] (assumed pre-sorted by priority ASC, creationTime ASC, taskId ASC)
    /// that fit within [config] capacity given currently [running] tasks.
    static func selectNextToStart(
        config: HoldingQueueConfig,
        queued: [QueuedTaskMeta],
        running: [StoredTaskRow]
    ) -> [String] {
        guard !queued.isEmpty else { return [] }
        if !config.isActive {
            return queued.map { $0.taskId }
        }
        var total = 0
        var byHost = [String: Int]()
        var byGroup = [String: Int]()
        var runningIds = Set<String>()
        for row in running where row.parentTaskId == nil && row.taskType != "LogicalTask" {
            runningIds.insert(row.taskId)
            total += 1
            byHost[row.host, default: 0] += 1
            byGroup[row.group, default: 0] += 1
        }
        if total >= config.maxConcurrent {
            return []
        }
        var selected = [String]()
        for item in queued {
            if total >= config.maxConcurrent {
                break
            }
            if runningIds.contains(item.taskId) {
                continue
            }
            if byHost[item.host, default: 0] < config.maxConcurrentByHost &&
                byGroup[item.group, default: 0] < config.maxConcurrentByGroup {
                selected.append(item.taskId)
                runningIds.insert(item.taskId)
                total += 1
                byHost[item.host, default: 0] += 1
                byGroup[item.group, default: 0] += 1
            }
        }
        return selected
    }

    static func canStartImmediately(
        config: HoldingQueueConfig,
        host: String,
        group: String,
        queuedCount: Int,
        running: [StoredTaskRow]
    ) -> Bool {
        guard config.isActive else { return true }
        guard queuedCount == 0 else { return false }
        var total = 0
        var hostCount = 0
        var groupCount = 0
        for row in running where row.parentTaskId == nil && row.taskType != "LogicalTask" {
            total += 1
            if row.host == host {
                hostCount += 1
            }
            if row.group == group {
                groupCount += 1
            }
        }
        return total < config.maxConcurrent &&
            hostCount < config.maxConcurrentByHost &&
            groupCount < config.maxConcurrentByGroup
    }
}
