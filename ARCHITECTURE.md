# Architecture & Design

This document describes the internal architecture of `background_downloader` for human and AI maintainers. It explains how the Dart, Android, and iOS layers fit together, why state is structured the way it is, and where each responsibility lives.

> **Maintenance note:** Update this document alongside code changes whenever SQLite tables, `TaskState` transitions, generation fencing, or module boundaries change.

---

## 1. Design Philosophy & Why

Background transfers run across process kills, OS job schedulers, network transitions, and headless app wakes when no Flutter UI isolate is alive. Keeping orchestration in Dart or splitting state across ad-hoc native maps creates split-brain bugs (e.g., stale WorkManager/`URLSession` callbacks overwriting newly resumed tasks, lost resume data after termination, or race conditions between queues and dependencies).

The architecture is built around four principles:

1. **Native ownership on mobile (`Android` & `iOS`), Dart ownership on Desktop & Web:**
   - On Android and iOS, native code owns the full lifecycle from enqueue through dependency gating, delayed scheduling, holding-queue admission, retries, transfers, composite chunk coordination, and notifications. A download or upload runs to completion or retries without waking Dart unless an event needs delivery or a user-configured Dart callback (`TaskOptions` / `LogicalTaskHandler`) must execute.
   - Desktop (`Windows`, `Linux`, `macOS`) runs in Dart via `DesktopDownloader`; Web runs via `WebDownloader` with conditional imports so web builds never pull in `dart:ffi` or desktop internals.
2. **One durable source of truth (`TaskStore` v2 SQLite):**
   - Every pending, queued, scheduled, retrying, running, paused, failed-resumable, or notification-tap record lives in one SQLite WAL database instead of separate `SharedPreferences`/`UserDefaults` JSON maps or file-per-record Localstore directories.
   - Even the Dart `Database` (`FileDownloader().database`) defaults on mobile to `NativePersistentStorage`, storing `TaskRecord` rows inside the native `task_records` SQLite table while preserving the public Dart `Database` and custom `PersistentStorage` contracts.
3. **Plan-Commit-Execute concurrency:**
   - State mutations happen inside short, synchronous SQLite transactions protected by `coordinatorMutex` (Android) or `actor TaskCoordinator` (iOS).
   - **Locks and transactions are always released before dispatching OS work, network requests, or Dart callbacks**, preventing deadlocks with delegate callbacks or re-entrant channel calls.
4. **Generation fencing (`generation`):**
   - Every active task attempt carries a monotonically increasing integer `generation` stored in `tasks.generation` and embedded in OS execution handles (`inputData` / UIDT `PersistableBundle` on Android, `URLSessionTask.taskDescription` on iOS).
   - Stale OS completions, late progress callbacks, and superseded delayed wakes compare their token against the database row and drop themselves harmlessly if the generation no longer matches.

---

## 2. Cross-Platform Module Map

| Responsibility | Dart (`lib/src/`) | Android (`android/.../background_downloader/`) | iOS (`ios/.../Sources/background_downloader/`) |
|---|---|---|---|
| Public facade & streams | `file_downloader.dart`, `task.dart`, `models.dart` | — | — |
| Downloader abstraction | `base_downloader.dart` | — | — |
| Platform bridge | `native_downloader.dart`, `desktop/`, `web_downloader.dart` | `BDPlugin.kt` | `BDPlugin.swift`, `BackgroundDownloaderPlugin.swift` |
| Unified SQLite models & repo | — | `TaskStoreModels.kt`, `TaskStore.kt` | `TaskStoreModels.swift`, `TaskStore.swift` |
| Legacy v1→v2 upgrade cleanup | — | `NativeStore.kt` | `NativeStore.swift` |
| Core orchestrator & queues | — | `TaskCoordinator.kt`, `TaskCoordinatorLifecycle.kt`, `TaskCoordinatorControls.kt`, `TaskCoordinatorEvents.kt` | `TaskCoordinator.swift`, `TaskCoordinator+Lifecycle.swift`, `TaskCoordinator+Controls.swift`, `TaskCoordinator+Events.swift` |
| Pure policies & registries | `queue/` (desktop) | `RetryPolicy.kt`, `DependencyEvaluator.kt`, `SlotScheduler.kt`, `ActiveTransferRegistry.kt`, `TransferDispatcher.kt` | `RetryPolicy.swift`, `DependencyEvaluator.swift`, `SlotScheduler.swift`, `ActiveTransferRegistry.swift`, `TransferDispatcher.swift` |
| Reliable event delivery | — | `QueueService.kt` | `EventOutbox.swift` |
| OS transfer execution | — | `TransferWorker.kt`, `UIDTJobService.kt`, `DelayedWakeWorker.kt`, `TaskRunner.kt`, `DownloadTaskRunner.kt`, `UploadTaskRunner.kt`, `DataTaskRunner.kt` | `UrlSessionDelegate.swift`, `Uploader.swift`, `TaskFunctions.swift` |
| Legacy WorkManager shims | — | `DownloadTaskWorker.kt`, `UploadTaskWorker.kt`, `DataTaskWorker.kt`, `ParallelDownloadTaskWorker.kt`, `UpdateNotificationWorker.kt` | — |
| Composite & protocol tasks | `chunk.dart`, `logical_task/`, `tus/`, `s3/`, `gcs/`, `hls/`, `dash/`, `callback_task/` | `ParallelDownloadTaskRunner.kt`, `LogicalTaskManager.kt`, `Callbacks.kt` | `ParallelDownloader.swift`, `LogicalTaskManager.swift`, `Callbacks.swift` |
| Notifications & taps | `models.dart` | `Notifications.kt`, `NotificationReceiver.kt`, `NotificationTapStore.kt` | `Notifications.swift` |
| User-facing record DB | `database.dart`, `persistent_storage.dart` | `task_records` table + `BDPlugin.kt` | `task_records` table + `BDPlugin.swift` |
| Permissions, URI, Auth, Wi-Fi | `permissions.dart`, `uri/`, `options/` | `PermissionsService.kt`, `UriUtils.kt`, `Auth.kt`, `WiFi.kt`, `OpenFile.kt`, `SharedStorage.kt` | `Permissions.swift`, `UriUtils.swift`, `Auth.swift`, `WiFi.swift`, `OpenFile.swift`, `SharedStorage.swift` |

---

## 3. Unified SQLite `TaskStore` (v2)

- **Database files:**
  - Android: `com.bbflight.background_downloader.db` (`DB_VERSION = 2`), opened by `SqliteNativeStore` (`NativeStore.kt`) with Write-Ahead Logging (`enableWriteAheadLogging()`), `PRAGMA synchronous=NORMAL`, `PRAGMA busy_timeout=5000`, and `writeLock` serializing transactions/writes while reads use `readableDatabase`.
  - iOS: `background_downloader.sqlite` under Application Support (`background_downloader/` subdirectory, excluded from iCloud backup when configured), accessed via `TaskStore` (`TaskStore.swift`) backed by `NativeStore.swift`'s serial `DispatchQueue`.

### Schema Tables

| Table | Purpose |
|---|---|
| `tasks` | Single row per active/resumable task (`task_id` PK). Holds `state`, `generation`, normalized routing columns (`task_group`, `host`, `task_type`, `parent_task_id`, `priority`, `creation_time`), `task_json`, `notification_config_json`, `resume_data_json`, `can_resume`, `next_run_at_ms`, retry tracking (`retry_high_water_bytes`, `retry_total_used`), dependency flags (`dep_requires_status`, `dep_matched_any`), `composite_state_json`, `platform_ref`, and `temp_file_path`. |
| `task_dependencies` | Edge table `(task_id, depends_on_id)` indexed by `depends_on_id` for $O(\text{dependents})$ lookup when a prerequisite task finishes. |
| `recent_completions` | Short-lived log of finished top-level tasks `(task_id, status_ordinal, finished_at_ms)` enabling late-submitted dependent tasks to resolve immediately within a 10-second window. |
| `undelivered_events` | Durable backlog `(event_type, task_id, payload)` persisted when Flutter's background channel cannot accept status/progress updates (app backgrounded/terminated); flushed on `popStatusUpdates` / `popProgressUpdates`. |
| `notification_taps` | Tappable notification metadata `(notification_id, token, task_json, notification_config_json, notification_type, updated_at_ms)` allowing tap actions to resolve safely across app restarts without packing huge extras into intents/userInfo. |
| `settings` | Key/value metadata (`migrated_v1_to_v2`, `migrated_logical_tasks_v2`, `migrated_localstore_task_records`, `next_uidt_job_id`). |
| `task_records` | Backing store for Dart's `Database` (`task_id`, `task_group`, `status_ordinal`, `progress`, `expected_file_size`, `creation_time`, `record_json`, `updated_at_ms`). |

### Task State Lifecycle

Every row in `tasks.state` is one of seven `TaskState` values:

```mermaid
stateDiagram-v2
    [*] --> dependent: "has startAfterTaskIds"
    [*] --> scheduled: "has future earliestStartTime"
    [*] --> queued: "holding queue active"
    [*] --> running: "immediate dispatch"

    dependent --> scheduled: "prerequisite met + future start"
    dependent --> queued: "prerequisite met + holding queue"
    dependent --> running: "prerequisite met + immediate"
    dependent --> [*]: "prerequisite mismatch or 24h expiry"

    scheduled --> queued: "wake fired + holding queue"
    scheduled --> running: "wake fired + immediate"

    queued --> running: "SlotScheduler admits task"

    running --> retrying: "retryable failure"
    retrying --> queued: "retry delay elapsed + holding queue"
    retrying --> running: "retry delay elapsed + immediate"

    dependent --> paused: "pause requested"
    scheduled --> paused: "pause requested"
    queued --> paused: "pause requested"
    running --> paused: "pause requested + resume data saved"
    paused --> running: "resume requested"

    running --> failed_resumable: "terminal failure with resume data"
    failed_resumable --> running: "resume requested"

    running --> [*]: "complete / non-resumable fail / cancel"
    retrying --> [*]: "cancel"
    paused --> [*]: "cancel / reset"
    failed_resumable --> [*]: "deleteResumeData / reset"
```

Note on composite tasks: `ParallelDownloadTask` and `LogicalTask` parents are stored in `tasks` with `composite_state_json`, and child tasks are linked via `parent_task_id`. Both parents and children participate in unified cleanup on `cancel` and `reset`.

### Legacy v1→v2 Fail-and-Drop Upgrade

On first startup of v2 storage (guarded by `settings["migrated_v1_to_v2"] = "1"`), `NativeStore.cleanupLegacyV1StorageIfNeeded` (Android `NativeStore.kt`, iOS `NativeStore.swift`) performs a one-time fail-and-drop cleanup: any unfinished top-level tasks found in legacy `SharedPreferences` / `UserDefaults` or legacy v1 `kv_store` / `holding_queue` SQLite tables are recorded as failed (`TaskStatus.failed`, `"Task failed due to storage upgrade"`) in `undelivered_events`, legacy v1 tables are dropped, and legacy key-value preference maps are cleared once the SQLite transaction commits. Once support for upgrading pre-v2 installations is no longer needed in a future major release, the legacy cleanup helpers and the legacy WorkManager worker classes (`DownloadTaskWorker.kt`, `UploadTaskWorker.kt`, `DataTaskWorker.kt`, `ParallelDownloadTaskWorker.kt`, `UpdateNotificationWorker.kt`) can be removed cleanly without affecting v2 behavior.

---

## 4. Orchestration Pipeline (`TaskCoordinator`)

Submission flows through `TaskCoordinator.submit` (Android) / `TaskCoordinator.enqueue` (iOS) in deterministic gate order:

```mermaid
flowchart TD
    Submit["submit / enqueue"] --> Deps{"DependencyEvaluator\nstartAfterTaskIds?"}
    Deps -->|Discard| Drop["Drop without enqueueing"]
    Deps -->|Wait| DepRow["Insert tasks row (state = dependent)"]
    Deps -->|Proceed| Sched{"Scheduled?\nearliestStartTime in future?"}
    Sched -->|Yes| SchedRow["Insert tasks row (state = scheduled)\nSchedule DelayedWakeWorker / earliestBeginDate"]
    Sched -->|No| Comp{"Composite task?\nLogicalTask / Parallel?"}
    Comp -->|LogicalTask| LTM["LogicalTaskManager\n(with HQ/sched bypassed if triggered later)"]
    Comp -->|Regular / Parallel| HQ{"HoldingQueue active\nand not bypassed?"}
    HQ -->|Yes| QRow["Insert tasks row (state = queued)\nadvanceQueue() via SlotScheduler"]
    HQ -->|No| RunRow["Upsert tasks row (state = running, ++generation)\nTransferDispatcher -> OS scheduler"]
```

- **`DependencyEvaluator`**: Evaluates `startAfterTaskIds` and `startAfterStatus` against active rows and `recent_completions` (10s window), detects dependency cycles on insert, cancels or launches dependents inside `onTaskFinalStatus` / `processCompletionInStore`, and purges stalled dependents older than 24h every 100 accesses.
- **`SlotScheduler`**: Pure priority-ascending, FIFO (`creationTime`, then `taskId`) admission filter enforcing `maxConcurrent`, `maxConcurrentByHost`, and `maxConcurrentByGroup` against active slots in `ActiveTransferRegistry`.
- **`RetryPolicy`**: Pure retry decision engine supporting both standard exponential backoff ($2^{k+1}$ seconds) and configurable `TaskRetryConfig` (initial/max delay, jitter, total retry cap, and high-water-mark progress resets when `durableBytes - highWaterBytes >= minProgressBytes`).
- **`ActiveTransferRegistry`**: Thread-safe ephemeral registry keyed by `(taskId, generation)` tracking pause requests, cancel hooks, in-flight transfer progress/MIME state, and `taskCanResume` waiters. Keys prevent a slow cleanup from affecting a newly started run of the same `taskId`.
- **Reconciliation & Watchdogs**:
  - At startup (`reconcileRunningWithOs` on Android) or before advancing queues, `TaskCoordinator` cross-checks `running` rows in SQLite against OS schedulers (`WorkManager`, `JobScheduler`, `URLSession`) so crashed/swiped tasks are cleaned up rather than permanently hogging holding-queue slots.
  - Wi-Fi preference changes (`WiFi.kt` / `WiFi.swift`) reconcile running/queued tasks safely through the coordinator.
- **Channel Delivery (`QueueService.kt` & `EventOutbox.swift`)**:
  - Delivers status and progress updates FIFO to Flutter's background `MethodChannel` and atomically writes fallback payloads to `undelivered_events` whenever Dart is unreachable or `forceFailPostOnBackgroundChannel` is set.

---

## 5. OS Execution Backends & Generation Fencing

### Android

- **`TransferWorker`** (unified WorkManager `CoroutineWorker`) and **`UIDTJobService`** (Android 14+ / API 34+ `JobService` for priority-0 User-Initiated Data Transfers) both implement `TaskJobContext`, receive `(taskId, generation)` via extras/inputData, hydrate the task from `TaskStore`, and delegate execution to `TaskRunnerFactory` (`DownloadTaskRunner`, `UploadTaskRunner`, `DataTaskRunner`, `ParallelDownloadTaskRunner`).
- **`DelayedWakeWorker`** handles both future `scheduled` starts and `retrying` backoffs, carrying `(taskId, generation, wakeKind)` so canceled or replaced tasks are ignored immediately when woken.
- **Generation fencing** compares `WorkerParameters` / `PersistableBundle` generation against `tasks.generation` before starting and before committing completion in `onTransferFinished`.

### iOS

- **`URLSessionTransferDispatcher`** launches downloads, uploads (`Uploader.swift`), data requests, and background-scheduled sentinel tasks on the background `URLSession`.
- **`TaskDescriptionCodec`** encodes compact `bd2:<generation>:<taskId>` (or `bd2:sentinel:<generation>:<taskId>` for scheduled `LogicalTask` wakeups) into `URLSessionTask.taskDescription`, keeping OS payloads minimal and preventing stale delegate callbacks after `UrlSessionDelegate` events arrive.
- Delegate callbacks (`didWriteData`, `didFinishDownloadingTo`, `didCompleteWithError`, `willBeginDelayedRequest`) route synchronously/asynchronously into `TaskCoordinator` with the resolved generation.

---

## 6. Composite Tasks (`ParallelDownloadTask` & `LogicalTask`)

- **Native ownership:** `ParallelDownloadTask` and `LogicalTask` parents are persisted in `tasks` alongside their JSON state (`composite_state_json`), enabling pause, cancel, reset, notifications, `allTasks`, and `taskForId` to treat composite tasks identically to single-transfer tasks.
- **`ParallelDownloadTask`:** Splits range downloads natively (`ParallelDownloadTaskRunner` / `ParallelDownloader`), persists chunk progress in `composite_state_json`, routes child chunk updates back to the parent via `parent_task_id`, and stitches chunks cleanly.
- **`LogicalTask`:** Coordinates protocol-specific multi-step workflows (`tus`, `s3`, `gcs`, `hls`, `dash`, `callback`) by invoking registered `@pragma('vm:entry-point')` Dart handlers (either on the main isolate or a background headless Flutter engine via `Callbacks.kt` / `Callbacks.swift` when the app was killed). Sub-tasks execute through normal native `TransferDispatcher` transfers (`DownloadTask`/`UploadTask`/`DataTask`); on Android, sub-tasks inherit foreground/UIDT eligibility from the parent while anchoring status notifications to the parent `LogicalTask`'s notification ID.

---

## 7. Notifications & `NotificationTapStore`

- **Direct native posting:** Notifications are posted directly via `NotificationService` (`Notifications.kt` with a 300ms rate-limiting queue) and `Notifications.swift` (`UNUserNotificationCenter`), eliminating legacy WorkManager worker hops.
- **UIDT finalization on Android:** `NotificationService.beforeUIDTJobFinished` / `onUIDTJobFinished` coordinates terminal vs removal policies (`JOB_END_NOTIFICATION_POLICY_DETACH` / removal) so finished notifications remain visible (or dismiss cleanly when `complete` is `null`) even if the app exits as the job finishes.
- **Group notifications:** `GroupNotification` aggregates progress, `{numFinished}`, `{numFailed}`, and `{numTotal}` tokens across tasks sharing `groupNotificationId`.
- **Tap routing (`NotificationTapStore`):** Action buttons and taps store full `StoredNotificationTapRow` payloads in `TaskStore.notification_taps` keyed by `notificationId` + secure random `token`, keeping Android `Intent` extras small and resilient across process restarts.
- **Automated OS verification:** `testActiveNotifications` and `testCancelAllNotifications` inspect real delivered/active OS notifications via `NotificationManager.activeNotifications` (Android API 23+) and `UNUserNotificationCenter.deliveredNotifications()` (iOS) in [notifications_test.dart](example/integration_test/notifications_test.dart).

---

## 8. Dart `Database` & `NativePersistentStorage`

- **`Database`** (`lib/src/database.dart`) remains pure Dart and retains its full public API (`allRecords`, `recordForId`, `updates`, `trackTasks`, custom `PersistentStorage` constructor injection).
- **Default storage selection:**
  - On Android and iOS, `FileDownloader()` defaults to `NativePersistentStorage` (`lib/src/persistent_storage.dart`), which delegates `TaskRecord` CRUD and filtered queries (`group`, `status`) to SQLite `task_records` over `MethodChannel`, while `retrieveAllPausedTasks` / `retrieveAllResumeData` read natively stored state.
  - On Desktop, `FileDownloader()` continues to use `LocalStorePersistentStorage` (isolated background Localstore).
- **Automatic migration:** On mobile startup, `BasePersistentStorageMigrator` automatically migrates existing Localstore records into `NativePersistentStorage` (and cleans up the legacy files) — or migrates from `NativePersistentStorage` into a developer-supplied custom `PersistentStorage`.
- **Pending-updates flush barrier:** Because `trackTasks()` writes records asynchronously as updates arrive on the stream, `lib/src/database.dart` registers an internal `Expando`-backed flush barrier (bypassed inside `runInDatabaseUpdateZone` to avoid self-deadlock) so callers invoking `database.allRecords()` immediately after completion observe committed writes.

---

## 9. Verification Suite

| Layer | Command | Coverage |
|---|---|---|
| Dart static & unit tests | `flutter analyze` & `flutter test -j 2` | Models, JSON, desktop/web compatibility (`test/web_compatibility_test.dart`), database, callbacks, composite protocol unit tests |
| Android unit tests | `cd example/android && ./gradlew :background_downloader:compileDebugKotlin --rerun-tasks :background_downloader:testDebugUnitTest` | `TaskStore` (with [InMemoryTaskStore.kt](android/src/test/kotlin/com/bbflight/background_downloader/InMemoryTaskStore.kt) & SQLite), `TaskCoordinator`, `NotificationTapStore`, `NotificationResume`, UIDT finish, logical sub-task notifications, serialization, zero Kotlin warnings |
| iOS unit tests | `xcodebuild test -workspace example/ios/Runner.xcworkspace -scheme Runner -destination '...' -only-testing:background_downloader_tests -parallel-testing-enabled NO` | `TaskStoreTests`, `TaskCoordinatorTests`, `GroupNotificationTests`, `UriUtilsTest`, zero Swift warnings |
| Integration suite | `cd example && ./run_tests.sh [-d ios\|android\|macos]` | End-to-end contract across transfers, holding queue, retries, pause/resume, UIDT, databases, logical protocols, real OS notifications |
| App-kill E2E tests | `cd example/integration_test && ./killed_app_callback_runner.sh` | Real SIGKILL recovery for callbacks, logical tasks, and paused resume |
