//
//  DependencyEvaluator.swift
//  background_downloader
//
//  Dependency evaluation and completion plan computation on iOS.
//

import Foundation
import os.log

// MARK: - DependencyEvaluator

enum EnqueueDependencyDecision: Equatable {
    case startImmediately
    case wait([String], Bool)
    case discard
}

struct DependencyResolutionResult {
    let toLaunch: [StoredTaskRow]
    let toCancel: [StoredTaskRow]
    let expired: [StoredTaskRow]
}

final class DependencyEvaluator {
    static let recentCompletionWindowMs: Int64 = 10_000
    static let expirationWindowMs: Int64 = 24 * 60 * 60 * 1000
    static let purgeEveryNAccesses: Int = 100

    private let taskStore: TaskStore
    private let lock = NSLock()
    private var accessCount = 0

    init(taskStore: TaskStore) {
        self.taskStore = taskStore
    }

    static func isAnyMatchMode(status: TaskStatus?) -> Bool {
        guard let status else { return false }
        return status != .complete
    }

    static func isAnyMatchMode(rawValue: Int?) -> Bool {
        guard let rawValue, let status = TaskStatus(rawValue: rawValue) else {
            return false
        }
        return status != .complete
    }

    func evaluateDependencies(
        task: Task,
        nowMs: Int64,
        externalActiveCheck: (String) -> Bool
    ) -> EnqueueDependencyDecision {
        guard let rawDeps = task.options?.startAfterTaskIds, !rawDeps.isEmpty else {
            return .startImmediately
        }
        var seen = Set<String>()
        let deps = rawDeps.filter { !$0.isEmpty && seen.insert($0).inserted }
        if deps.isEmpty {
            return .startImmediately
        }

        let requiredStatus: TaskStatus?
        if let rawReq = task.options?.startAfterRequires {
            guard let status = TaskStatus(rawValue: rawReq), isFinalState(status: status) else {
                os_log("Invalid startAfterRequires %d for taskId %@", log: log, type: .info, rawReq, task.taskId)
                return .discard
            }
            requiredStatus = status
        } else {
            requiredStatus = nil
        }

        if taskStore.hasDependencyCycle(taskId: task.taskId, dependsOnIds: deps) {
            os_log("Dependency cycle detected for taskId %@", log: log, type: .info, task.taskId)
            return .discard
        }

        let anyMatchMode = Self.isAnyMatchMode(status: requiredStatus)
        var matchedAny = false
        var remaining = [String]()
        let minRecentMs = nowMs - Self.recentCompletionWindowMs

        for depId in deps {
            if let existing = taskStore.getTask(taskId: depId),
               TaskStoreConstants.activeStates.contains(existing.state) {
                remaining.append(depId)
                continue
            }
            if externalActiveCheck(depId) {
                remaining.append(depId)
                continue
            }
            if let recent = taskStore.getRecentCompletion(taskId: depId, minFinishedAtMs: minRecentMs),
               let recentStatus = TaskStatus(rawValue: recent.statusOrdinal) {
                if anyMatchMode {
                    if recentStatus == requiredStatus {
                        matchedAny = true
                    }
                } else if let requiredStatus, recentStatus != requiredStatus {
                    os_log(
                        "Prerequisite %@ finished with %d (required %d); discarding taskId %@",
                        log: log,
                        type: .info,
                        depId,
                        recentStatus.rawValue,
                        requiredStatus.rawValue,
                        task.taskId
                    )
                    return .discard
                }
                continue
            }
            os_log(
                "Prerequisite %@ for taskId %@ is neither active nor recently finished; discarding",
                log: log,
                type: .info,
                depId,
                task.taskId
            )
            return .discard
        }

        if remaining.isEmpty {
            if anyMatchMode && !matchedAny {
                return .discard
            }
            return .startImmediately
        }
        return .wait(remaining, matchedAny)
    }

    /// Reconciles inside a transaction whether any remaining dependencies finished while async checks ran,
    /// and if still waiting, persists [row] with `state = .dependent` and its `task_dependencies`.
    /// Returns:
    /// - `.wait(remaining, matchedAny)` if persisted as waiting
    /// - `.startImmediately` if all dependencies satisfied cleanly during reconciliation
    /// - `.discard` if a prerequisite finished with a mismatched status
    func commitDependentIfStillWaiting(
        row: StoredTaskRow,
        remainingIds: [String],
        initialMatchedAny: Bool,
        nowMs: Int64
    ) -> EnqueueDependencyDecision {
        do {
            return try taskStore.inTransaction {
                let anyMatchMode = Self.isAnyMatchMode(rawValue: row.depRequiresStatus)
                var matchedAny = initialMatchedAny
                var stillRemaining = [String]()
                let minRecentMs = nowMs - Self.recentCompletionWindowMs

                for depId in remainingIds {
                    if let recent = taskStore.getRecentCompletion(taskId: depId, minFinishedAtMs: minRecentMs),
                       let recentStatus = TaskStatus(rawValue: recent.statusOrdinal) {
                        if anyMatchMode {
                            if row.depRequiresStatus == recentStatus.rawValue {
                                matchedAny = true
                            }
                        } else if let reqRaw = row.depRequiresStatus, reqRaw != recentStatus.rawValue {
                            return .discard
                        }
                    } else {
                        stillRemaining.append(depId)
                    }
                }

                if stillRemaining.isEmpty {
                    if anyMatchMode && !matchedAny {
                        return .discard
                    }
                    return .startImmediately
                }

                var updatedRow = row
                updatedRow.state = .dependent
                updatedRow.depMatchedAny = matchedAny
                updatedRow.updatedAtMs = nowMs
                taskStore.upsertTask(updatedRow)
                taskStore.setDependencies(taskId: row.taskId, dependsOnIds: stillRemaining)
                return .wait(stillRemaining, matchedAny)
            }
        } catch {
            os_log("DependencyEvaluator commit error: %@", log: log, type: .error, error.localizedDescription)
            return .discard
        }
    }

    func collectExpiredDependentsIfDue(nowMs: Int64) -> [StoredTaskRow] {
        let shouldPurge: Bool = lock.withLock {
            accessCount += 1
            return accessCount % Self.purgeEveryNAccesses == 0
        }
        guard shouldPurge else { return [] }
        return popExpiredDependents(nowMs: nowMs)
    }

    func popExpiredDependents(nowMs: Int64) -> [StoredTaskRow] {
        do {
            return try taskStore.inTransaction {
                let expiredIds = taskStore.queryTasks(states: [.dependent], includeChildren: true)
                    .filter { nowMs - $0.createdAtMs >= Self.expirationWindowMs }
                    .map { $0.taskId }
                guard !expiredIds.isEmpty else { return [] }
                return taskStore.deleteTasksByIds(expiredIds, states: [.dependent])
            }
        } catch {
            os_log("DependencyEvaluator popExpired error: %@", log: log, type: .error, error.localizedDescription)
            return []
        }
    }

    func onTaskFinalStatus(taskId: String, status: TaskStatus, nowMs: Int64) -> DependencyResolutionResult {
        guard isFinalState(status: status) else {
            return DependencyResolutionResult(toLaunch: [], toCancel: [], expired: [])
        }
        let shouldPurge: Bool = lock.withLock {
            accessCount += 1
            return accessCount % Self.purgeEveryNAccesses == 0
        }

        do {
            return try taskStore.inTransaction {
                taskStore.putRecentCompletion(
                    RecentCompletionRow(
                        taskId: taskId,
                        statusOrdinal: status.rawValue,
                        finishedAtMs: nowMs
                    )
                )
                taskStore.pruneRecentCompletions(beforeMs: nowMs - Self.recentCompletionWindowMs)

                var expired = [StoredTaskRow]()
                if shouldPurge {
                    let expiredIds = taskStore.queryTasks(states: [.dependent], includeChildren: true)
                        .filter { nowMs - $0.createdAtMs >= Self.expirationWindowMs }
                        .map { $0.taskId }
                    if !expiredIds.isEmpty {
                        expired = taskStore.deleteTasksByIds(expiredIds, states: [.dependent])
                    }
                }

                var queue: [(id: String, finalStatus: TaskStatus, isInitial: Bool)] = [(taskId, status, true)]
                var visited = Set<String>()
                var toLaunch = [StoredTaskRow]()
                var toCancel = [StoredTaskRow]()

                while !queue.isEmpty {
                    let item = queue.removeFirst()
                    guard visited.insert(item.id).inserted else { continue }

                    if !item.isInitial {
                        taskStore.putRecentCompletion(
                            RecentCompletionRow(
                                taskId: item.id,
                                statusOrdinal: item.finalStatus.rawValue,
                                finishedAtMs: nowMs
                            )
                        )
                    }

                    let dependentIds = taskStore.findDependentTaskIds(dependsOnId: item.id)
                    guard !dependentIds.isEmpty else { continue }

                    let dependentRows = taskStore.queryTasksByIds(dependentIds)
                    for var row in dependentRows where row.state == .dependent {
                        if Self.isAnyMatchMode(rawValue: row.depRequiresStatus) {
                            if let reqRaw = row.depRequiresStatus, reqRaw == item.finalStatus.rawValue {
                                row.depMatchedAny = true
                            }
                            taskStore.removeDependency(taskId: row.taskId, dependsOnId: item.id)
                            let remaining = taskStore.getDependencies(taskId: row.taskId)
                            if remaining.isEmpty {
                                if row.depMatchedAny {
                                    var updated = row
                                    updated.depMatchedAny = true
                                    updated.updatedAtMs = nowMs
                                    taskStore.upsertTask(updated)
                                    toLaunch.append(updated)
                                } else {
                                    if let deleted = taskStore.deleteTask(taskId: row.taskId) {
                                        toCancel.append(deleted)
                                        queue.append((deleted.taskId, .canceled, false))
                                    }
                                }
                            } else {
                                row.updatedAtMs = nowMs
                                taskStore.upsertTask(row)
                            }
                            continue
                        }

                        // All-match mode (nil or .complete)
                        if let reqRaw = row.depRequiresStatus, reqRaw != item.finalStatus.rawValue {
                            if let deleted = taskStore.deleteTask(taskId: row.taskId) {
                                toCancel.append(deleted)
                                queue.append((deleted.taskId, .canceled, false))
                            }
                            continue
                        }

                        taskStore.removeDependency(taskId: row.taskId, dependsOnId: item.id)
                        let remaining = taskStore.getDependencies(taskId: row.taskId)
                        if remaining.isEmpty {
                            toLaunch.append(row)
                        }
                    }
                }

                return DependencyResolutionResult(toLaunch: toLaunch, toCancel: toCancel, expired: expired)
            }
        } catch {
            os_log("DependencyEvaluator onTaskFinalStatus error: %@", log: log, type: .error, error.localizedDescription)
            return DependencyResolutionResult(toLaunch: [], toCancel: [], expired: [])
        }
    }
}
