# Lifecycle & Queue Management

## Managing tasks and the queue

## Canceling, pausing and resuming tasks

To enable pausing, set the `allowPause` field of the `Task` to `true` (or use `TransferHint.largeFile` / `TransferHint.userInitiated`).

When using the [Transfer API](transfers.md), you can control the transfer directly via its handle:
* `await transfer.pause()` to pause
* `await transfer.resume()` to resume
* `await transfer.cancel()` to cancel
* `await transfer.allowCellular()` to override a WiFi restriction if held

At the `FileDownloader` level, call:
* `cancel` to cancel a task
* `cancelAll` to cancel all tasks currently running, a specific list of tasks, or all tasks in a `group`.
* `cancelTaskWithId` to cancel the tasks with that taskId
* `cancelTasksWithIds` to cancel all tasks with a `taskId` in the provided list of taskIds
* `pause` to attempt to pause a task. Pausing is only possible for download GET requests, only if the `Task.allowPause` field is true, and only if the server supports pause/resume. Soon after the task is running (`TaskStatus.running`) you can call `taskCanResume` which will return a Future that resolves to `true` if the server appears capable of pause & resume. If it is not, then `pause` will have no effect and return false
* `pauseAll` to attempt to pause a all tasks currently running, a specific list of tasks, or all tasks in a `group`. Returns a list of tasks that were paused
* `resume` to resume a previously paused task (or certain failed tasks), which returns true if resume appears feasible. The task status will follow the same sequence as a newly enqueued task. If resuming turns out to be not feasible (e.g. the operating system deleted the temp file with the partial download) then the task will either restart as a normal download, or fail.
* `resumeAll` to resume all tasks currently paused, a specific list of tasks, or all tasks in a `group`. Returns a list of tasks that were resumed


To manage or query the queue of waiting or running tasks, call:
* `reset` to reset the downloader, which cancels all ongoing download tasks (may not yield proper status updates)
* `allTaskIds` to get a list of `taskId` values of all tasks currently active (i.e. not in a final state). You can exclude tasks waiting for retries by setting `includeTasksWaitingToRetry` to `false`. Paused tasks are included in this list
* `allTasks` to get a list of all tasks currently active (i.e. not in a final state). You can exclude tasks waiting for retries by setting `includeTasksWaitingToRetry` to `false`. Paused tasks are included in this list
* `taskForId` to get the `Task` for the given `taskId`, or `null` if not found.
* `tasksFinished` to check if all tasks have finished (successfully or otherwise)

Each of these methods accept a `group` parameter that targets the method to a specific group. If tasks are enqueued with a `group` other than default, calling any of these methods without a group parameter will not affect/include those tasks - only the default tasks.
Methods `allTasks` and `allTaskId` return all tasks regardless of group if argument `allGroups` is set to `true`.

**NOTE:** Only tasks that are active (ie. not in a final state) are guaranteed to be returned or counted, but returning a task does not guarantee that it is active.
This means that if you check `tasksFinished` when processing a task update, the task you received an update for may still show as 'active', even though it just finished, and result in `false` being returned. To fix this, pass that task's taskId as `ignoreTaskId` to the `tasksFinished` call, and it will be ignored for the purpose of testing if all tasks are finished: 
```dart
void downloadStatusCallback(TaskStatusUpdate update) async {
    // process your status update, then check if all tasks are finished
    final bool allTasksFinished = update.status.isFinalState && 
        await FileDownloader().tasksFinished(ignoreTaskId: update.task.taskId) ;
    print('All tasks finished: $allTasksFinished');
  }
```

## Destructively cleaning temporary transfer files

Applications that intentionally never restore transfers across launches can explicitly purge resumable state and legacy temporary files:

```dart
await FileDownloader().cleanUpTempFiles();
```

This operation is intentionally destructive. It makes a best-effort attempt to cancel every known task, permanently removes all paused and resume data, deletes files referenced by that data, and scans known staging directories for current and legacy `com.bbflight.background_downloader...` filenames. It is never called automatically by `start()`.

Old plugin releases did not durably record ownership of every temporary file. The legacy filename scan can therefore delete an unrelated or completed file with the same name. Do not call cleanup while any application code, isolate, notification action, or native worker may enqueue or resume a task. Applications using a custom staging directory must pass it explicitly:

```dart
await FileDownloader().cleanUpTempFiles(
  additionalDirectories: ['/path/to/custom/staging'],
);
```

Directories are scanned only at their top level. Bare integer and UUID filenames produced by some old parallel-download and iOS upload implementations are not scanned heuristically because they cannot be distinguished from unrelated files. They are removed only when surviving resume metadata identifies their exact paths.

## Grouping & Scoped Isolation

### Scoped Namespaces (`FileDownloader.scoped`)
If you are writing a package, plugin, or separate app subsystem, use `FileDownloader.scoped('my_namespace')` instead of managing custom group names manually:
```dart
final downloader = FileDownloader.scoped('media_module');
final transfer = await downloader.transfers.start(task);
```
Scoped downloaders automatically prefix groups under the hood, ensuring your callbacks, queries, and `reset` calls are isolated from other modules without conflicting.

### Grouping Tasks
Because an app may require different types of downloads, and handle those differently, you can specify a `group` with your task, and register callbacks specific to each `group`. If no group is specified the default group `FileDownloader.defaultGroup` is used. For example, to create and handle downloads for group 'bigFiles':
```dart
FileDownloader().registerCallbacks(
    group: 'bigFiles',
    taskStatusCallback: bigFilesDownloadStatusCallback,
    taskProgressCallback: bigFilesDownloadProgressCallback);
final task = DownloadTask(
    group: 'bigFiles',
    url: 'https://google.com',
    filename: 'google.html',
    updates: Updates.statusAndProgress);
final successFullyEnqueued = await FileDownloader().enqueue(task);
```

The methods `registerCallBacks`, `unregisterCallBacks`, `reset`, `allTaskIds`, `allTasks` and `tasksFinished` all take an optional `group` parameter to target tasks in a specific group. Note that if tasks are enqueued with a `group` other than default, calling any of these methods without a group parameter will not affect/include those tasks - only the default tasks.

If you listen to the `updates` stream instead of using callbacks, you can test for the task's `group` field in your listener, and process the update differently for different groups.

## Holding Queue and Custom Task Queues

Once you `enqueue` (or `transfers.start`) a task with `FileDownloader`, it is handed to the native OS queue (e.g. Android `WorkManager` / iOS `URLSession`). When you need to limit concurrency or enforce priority ordering across many tasks, **use the native `HoldingQueue` for almost all use cases**:

* **`HoldingQueue` *(Recommended)*:** A native queue configured via `FileDownloader().configure` that limits how many tasks run concurrently (in total, by host, or by group) while respecting task priority and creation time. On iOS and Android, it is backed by native persistent storage, so queued tasks continue to be dispatched while your app is suspended in the background and survive app termination. You do not need to change how you start or query tasks (`transfers.start`, `enqueue`, `enqueueAll`, `taskForId`, `cancelTasksWithIds`).
* **`TaskQueue` / `MemoryTaskQueue` *(Specialized Dart use cases only)*:** A Dart-side queue sitting in front of `FileDownloader().enqueue` where you call `tq.add(task)` instead of `FileDownloader().enqueue(task)`. Only use this if you specifically need custom Dart scheduling/prioritization logic or enqueue rate pacing (`minInterval`) that `HoldingQueue` does not cover, and keep its background-suspension and memory-drop limitations in mind.

### Holding Queue

Use a holding queue to limit the number of tasks running concurrently across the app. Activate it once at startup via `configure`:

```dart
await FileDownloader().configure(
  globalConfig: (
    Config.holdingQueue,
    (3, 2, 1), // (maxConcurrent, maxConcurrentByHost, maxConcurrentByGroup)
  ),
);
```

This sets `maxConcurrent` to `3`, `maxConcurrentByHost` to `2`, and `maxConcurrentByGroup` to `1`. Pass `null` for any parameter you want to leave unconstrained (on Desktop, `maxConcurrent: null` defaults to `10`). To deactivate it, configure `(Config.holdingQueue, Config.never)` when the queue is empty.

Using the holding queue adds a queue on the native side where waiting tasks stay until a concurrency slot opens before being enqueued with Android `WorkManager` or iOS `URLSession`. Because the holding queue lives on the native side with persistent storage on iOS and Android, tasks continue getting promoted from the holding queue even while the app is suspended or after an app restart (on Desktop, queued tasks run while the app process remains active).

When using a holding queue:
* Tasks are promoted out of the queue based on their `priority` and time of creation, subject to `maxConcurrent`, `maxConcurrentByHost`, and `maxConcurrentByGroup`.
* Status updates remain consistent: you receive `TaskStatus.enqueued` immediately upon calling `enqueue`, no duplicate `enqueued` update when the task moves into Android `WorkManager` or iOS `URLSession` (though if that underlying enqueue fails, the task fails), and `TaskStatus.running` as usual once execution begins.
* The holding queue and the underlying native queues are treated as a single queue for queries and controls such as `taskForId` and `cancelTasksWithIds`—there is no separate state to manage in Dart.

### Custom Dart Task Queues (`MemoryTaskQueue`)

Only reach for a `TaskQueue` (subclassing `MemoryTaskQueue` or implementing the `TaskQueue` interface) when `HoldingQueue` cannot express your requirement—specifically:
* **Custom Dart scheduling/concurrency rules**: Implementing your own selection, filtering, or priority rules in Dart by subclassing `MemoryTaskQueue` or implementing `TaskQueue`.
* **Rate pacing with `minInterval`**: Spacing out when tasks are enqueued dynamically over time. Note that if all tasks are known upfront and you just want to avoid overwhelming `enqueue` in a loop, use `enqueueAll` (or `transfers.startAll`) paired with `HoldingQueue` instead.

A `TaskQueue` sits in front of `FileDownloader` and calls `FileDownloader().enqueue` internally, so you call `tq.add(task)` instead of `FileDownloader().enqueue(task)`:

```dart
final tq = MemoryTaskQueue();
tq.maxConcurrent = 5; // no more than 5 tasks active at any one time
tq.maxConcurrentByHost = 2; // no more than two tasks talking to the same host at the same time
tq.maxConcurrentByGroup = 3; // no more than three tasks from the same group active at the same time
FileDownloader().addTaskQueue(tq); // 'connects' the TaskQueue to the FileDownloader
FileDownloader().updates.listen((update) { // listen to updates as per usual
  print('Received update for ${update.task.taskId}: $update');
});
for (var n = 0; n < 100; n++) {
  final task = DownloadTask(url: workingUrl, metaData: 'task #$n'); // define task
  tq.add(task); // add to queue. The queue makes the FileDownloader().enqueue call
}
```

Because an error can occur later when `TaskQueue` actually calls `FileDownloader().enqueue`, listen to `tq.enqueueErrors` for tasks that fail to enqueue.

> [!WARNING]
> **`MemoryTaskQueue` background and termination limitations:**
> * **Suspends in background**: Because `TaskQueue` runs in Dart, it stops draining when the OS suspends your app in the background—tasks still waiting in the queue will not be handed off to native `WorkManager` or `URLSession` until the app wakes in the foreground.
> * **Dropped if killed/evicted in background**: `MemoryTaskQueue` stores waiting tasks strictly in memory. If the OS terminates your app or aggressively drops it in the background, any tasks still waiting in `MemoryTaskQueue` are lost (unlike tasks in `HoldingQueue` or already enqueued natively).
> * Unless you add your own persistence by subclassing `MemoryTaskQueue`, reserve `TaskQueue` for situations where you expect the queue to empty while the app remains in the foreground.

## Changing WiFi requirements

By default, whether a task requires WiFi or not is determined by its `requireWiFi` property (iOS and Android only). To override this globally, call `FileDownloader().requireWifi` and pass one of the `RequireWiFi` enums:
* `asSetByTask` (default) lets the task's `requireWiFi` property determine if WiFi is required
* `forAllTasks` requires WiFi for all tasks
* `forNoTasks` does not require WiFi for any tasks

When calling `FileDownloader().requireWiFi`, all enqueued tasks will be canceled and rescheduled with the appropriate WiFi requirement setting. If the `rescheduleRunningTasks` parameter is true, all running download tasks will be rescheduled with the new WiFi requirement: on Android they are paused (if possible, independent of the task's `allowPause` property) and resumed, while on iOS they are canceled and restarted from scratch (because iOS resume data retains the original cellular access setting). If the `alsoRestartUploads` parameter is true (which requires `rescheduleRunningTasks` to also be true), running upload tasks will be forcefully canceled and restarted from scratch. All newly enqueued tasks will follow this setting as well.

Note that requiring WiFi enforces platform-specific network constraints:
* On **Android**, on API 28 (Android 9)+, tasks require a Wi-Fi connection with internet access (`TRANSPORT_WIFI`), preventing execution over cellular data even when reported as unmetered by the carrier. On older Android versions (below API 28), tasks require an unmetered network connection (`NETWORK_TYPE_UNMETERED`).
* On **iOS**, cellular access is disabled for the tasks. They will execute over any non-cellular connection (Wi-Fi or Ethernet), even if the Wi-Fi network is a mobile hotspot or metered.

The global setting persists across application restarts. Check the current setting by calling `FileDownloader().getRequireWiFiSetting`.

## Authentication and pre- and post-execution callbacks

A task may be waiting a long time before it gets executed, or before it has finished, and you may need to modify the task before it actually starts (e.g. to refresh an access token) or do something when it finishes (e.g. conditionally call your server to confirm an upload has finished). The normal listener or registered callback approach does not enable that functionality, and does not execute when the app is in a suspended state.

To facilitate more complex task management functions, consider using "native" callbacks:
* `beforeTaskStart`: a callback called before a task starts executing. The callback receives the `Task` and returns `null` if the task should continue, or a `TaskStatusUpdate` if it should not start - in which case the `TaskStatusUpdate` is posted as the last state update for the task
* `onTaskStart`: a callback called before a task starts executing, after `beforeTaskStart`. The callback receives the `Task` and returns `null` if it did not change anything, or a modified `Task` if it needs to use a different url or header. It is called after `onAuth` for token refresh, if that is set
* `onTaskFinished`: a callback called when the task has finished. The callback receives the final `TaskStatusUpdate`.
* `auth`: a class that facilitates management of authorization tokens and refresh tokens, and includes an `onAuth` callback similar to `onTaskStart`

To add a callback to a `Task`, set its `options` property, e.g. to add an onTaskStart callback:
```dart
final task = DownloadTask(url: 'https://google.com',
   options: TaskOptions(onTaskStart: myStartCallback));
```
where `myStartCallback` must be a top level or static function, and must be annotated with `@pragma("vm:entry-point")` to ensure it can be called from native code.

For most situations, using the event listeners or registered "regular" callbacks is recommended, as they run in the normal application context on the main isolate. Native callbacks are called directly from native code (iOS, Android or Desktop) and therefore behave differently:
* Native callbacks are called even when an application is suspended or killed
* On iOS, callbacks run in the main isolate while the app is alive or suspended, and in a headless background isolate if iOS relaunches a killed app for background `URLSession` events. Note that if your iOS app uses `UIScene` / `FlutterImplicitEngineDelegate` (the modern Flutter iOS template), forward `application(_:handleEventsForBackgroundURLSession:completionHandler:)` in `AppDelegate.swift` to `BDPlugin.handleEventsForBackgroundURLSession(identifier:completionHandler:)` so `URLSession` reconnects when woken in the background without a UI scene
* On Android, callbacks run in a shared background isolate, though there is no guarantee that every callback shares the same isolate as another callback
* On Desktop, callbacks run in the same isolate as the task, and every task has its own isolate

You should assume that the callback runs in an isolate, and has no access to application state or to plugins. Native callbacks are really only meant to perform simple "local" functions, operating only on the parameter passed into the callback function.

If your iOS app uses `UIScene` / `FlutterImplicitEngineDelegate`, forward background URLSession events in `ios/Runner/AppDelegate.swift`:
```swift
import UIKit
import Flutter
import background_downloader

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    // ...

    override func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if BDPlugin.handleEventsForBackgroundURLSession(
            identifier: identifier,
            completionHandler: completionHandler
        ) {
            return
        }
        super.application(
            application,
            handleEventsForBackgroundURLSession: identifier,
            completionHandler: completionHandler
        )
    }
}
```

> **Security note:** `TaskOptions.auth` (including `accessToken` and `refreshToken`) is serialized as part of the task and persisted on disk by the OS scheduler (`WorkManager`/`SharedPreferences` on Android, `URLSessionTask.taskDescription` on iOS). Prefer short-lived tokens or fetching/refreshing tokens dynamically inside `onAuth` or `onTaskStart` rather than embedding long-lived secrets in the `Task`.

### BeforeTaskStart
Callback with signature `Future<TaskStatusUpdate?> Function(Task task)`, called just before the task starts executing. Your callback receives the `task` and should return `null` if the task should proceed. If the task should end before it is started, return a `TaskStatusUpdate` object, which will be returned. The `TaskStatusUpdate` object must be consistent with normal updates of that type, e.g. an update with `status` set to `.canceled` cannot contain an `exception` or `responseStatusCode`. 

### OnTaskStart
Callback with signature`Future<Task?> Function(Task original)`, called just before the task starts executing, immediately after `BeforeTaskStart`. Your callback receives the `original` task about to start, and can modify this task if necessary. If you make modifications, you return the modified task - otherwise return null to continue execution with the original task. You can only change the task's `url` (including query parameters) and `headers` properties - making changes to any other property may lead to undefined behavior.

### OnTaskFinished
Callback with signature `Future<void> Function(TaskStatusUpdate taskStatusUpdate)`, called when the task has reached a final state (regardless of outcome). Your callback receives the final `TaskStatusUpdate` and can act on that.

### Scheduled Execution (`earliestStartTime`)

You can defer execution of a `Task` (including `DownloadTask`, `UploadTask`, `DataTask`, and `LogicalTask` / `CallbackTask`) until at or after a specific date and time using `TaskOptions(earliestStartTime: ...)`:

```dart
final task = DownloadTask(
  url: 'https://example.com/archive.zip',
  filename: 'archive.zip',
  options: TaskOptions(
    earliestStartTime: DateTime.now().add(const Duration(minutes: 30)),
  ),
);
await FileDownloader().enqueue(task);
```

While waiting for `earliestStartTime`, the task remains in `TaskStatus.enqueued`, appears in `allTasks()` / `taskForId()`, and can be canceled, reset, or (for eligible `DownloadTask`s) paused. If `earliestStartTime` is in the past at enqueue time, the task executes immediately.

> [!IMPORTANT]
> **Platform behavior & limitations for `earliestStartTime`:**
> * **Best-effort ("not before") scheduling**: The OS may delay execution past `earliestStartTime` based on battery, Doze mode, or network heuristics. It is not an exact real-time alarm.
> * **iOS**:
>   * Uses `URLSessionTask.earliestBeginDate` (and a lightweight sentinel `URLSessionDownloadTask` for `LogicalTask`s, which is canceled before any bytes are transferred).
>   * **Requires network reachability** to wake up and start (even for a `LogicalTask` / `CallbackTask` that makes no HTTP requests).
>   * Must begin (and for single-request tasks, complete) within the session's `resourceTimeout` ([`Config.resourceTimeout`](CONFIG.md#ios-timeouts), default 4 hours). If an error (such as `resourceTimeout`) occurs before the scheduled wake-up, the task fails with `TaskStatus.failed`.
>   * Not supported for `ParallelDownloadTask` (`chunks > 1`), which ignores `earliestStartTime` and starts immediately.
> * **Android**: Uses a `WorkManager` `OneTimeWorkRequest` with `initialDelay`. Survives app termination and device reboots, subject to Android Doze/battery optimization. Not supported for `ParallelDownloadTask`.
> * **Desktop (macOS, Windows, Linux)**: Uses an in-process Dart `Timer`, so scheduled tasks only execute while the application process remains running. Not supported for `ParallelDownloadTask`.

### Chaining & Dependent Tasks (`startAfterTaskIds`)

To delay a task until one or more earlier tasks finish—for example, running a follow-up upload, an aggregation step, or a post-download cleanup [`CallbackTask`](logical_tasks.md#5-scheduled--background-dart-callbacks-callbacktask)—set `startAfterTaskIds` (and optionally `startAfterRequires`) on [`TaskOptions`](https://pub.dev/documentation/background_downloader/latest/background_downloader/TaskOptions-class.html):

* **`startAfterTaskIds`**: A list of prerequisite `taskId` strings. **Every** listed prerequisite must finish before the dependent task is eligible to start (supporting fan-in from multiple concurrent prerequisites, fan-out where several tasks share a prerequisite, and multi-step chains).
* **`startAfterRequires`**: An optional final [`TaskStatus`](https://pub.dev/documentation/background_downloader/latest/background_downloader/TaskStatus.html) (`TaskStatus.complete`, `TaskStatus.failed`, `TaskStatus.notFound`, or `TaskStatus.canceled`; passing a non-final status throws `ArgumentError`). Its behavior adapts to the outcome you are matching:
  * **`TaskStatus.complete`** *(ALL match, fail-fast)*: **all** prerequisites must finish with `TaskStatus.complete`. If any prerequisite ends with a different final status, a waiting dependent task immediately transitions to `TaskStatus.canceled` (which also cascades to downstream dependents).
  * **`null`** *(ALL finish, any status — default)*: waits until **all** prerequisites reach any final status, then runs unconditionally.
  * **`TaskStatus.failed` / `TaskStatus.notFound` / `TaskStatus.canceled`** *(ANY match, wait for all)*: waits until **all** prerequisites have finished (preventing cleanup or rollback from colliding with still-running sibling tasks), and then runs if **any** prerequisite ended with that status; if all prerequisites finish without matching it, the dependent task transitions to `TaskStatus.canceled`. (To react to multiple failure outcomes separately, enqueue one dependent task for each status.)

```dart
final step1a = DownloadTask(
  url: 'https://example.com/part1.zip',
  filename: 'part1.zip',
  updates: Updates.statusAndProgress,
);
final step1b = DownloadTask(
  url: 'https://example.com/part2.zip',
  filename: 'part2.zip',
  updates: Updates.statusAndProgress,
);

// Runs only after BOTH step1a and step1b finish with TaskStatus.complete
final step2 = DownloadTask(
  url: 'https://example.com/manifest.json',
  filename: 'manifest.json',
  updates: Updates.statusAndProgress,
  options: TaskOptions(
    startAfterTaskIds: [step1a.taskId, step1b.taskId],
    startAfterRequires: TaskStatus.complete,
  ),
);

// Runs after BOTH finish, if EITHER step1a or step1b ended with TaskStatus.failed
final rollback = CallbackTask.create(
  callback: myRollbackCallback, // top-level @pragma('vm:entry-point')
  data: {'job': 'rollback_partial_batch'},
  startAfterTaskIds: [step1a.taskId, step1b.taskId],
  startAfterRequires: TaskStatus.failed,
);

await FileDownloader().enqueueAll([step1a, step1b, step2, rollback]);
```

You can also set `startAfterRequires: null` on a [`CallbackTask`](logical_tasks.md#5-scheduled--background-dart-callbacks-callbacktask) to execute unconditional cleanup after all prerequisites reach any final state:

```dart
final cleanup = CallbackTask.create(
  callback: myCleanupCallback, // top-level @pragma('vm:entry-point')
  data: {'job': 'post_download_cleanup'},
  startAfterTaskIds: [step1a.taskId, step1b.taskId],
  startAfterRequires: null, // run after any final outcome
);
await FileDownloader().enqueue(cleanup);
```

**Execution rules & edge cases:**

* **10-second recent-completions window**: Engines keep finished top-level task statuses for 10 seconds. At enqueue time, each prerequisite in `startAfterTaskIds` must either be currently active (including queued, retrying, scheduled, or waiting) or present in the 10-second recent-completions cache.
  * If all prerequisites have already finished within the last 10 seconds and satisfy `startAfterRequires`, the dependent task launches immediately.
  * If any prerequisite cannot be found in either active tasks or the 10-second cache, forms a dependency cycle, fails the fail-fast check for `TaskStatus.complete`, or all prerequisites have finished without matching a `failed`/`notFound`/`canceled` requirement, `enqueue()` returns `false` and the task is discarded with no status update.
* **Composing with `earliestStartTime`**: Both `startAfterTaskIds` and `earliestStartTime` can be set on the same `TaskOptions`. Once all prerequisites finish with matching status, execution still waits if `earliestStartTime` is still in the future.
* **24-hour stale expiration**: Waiting dependent tasks older than 24 hours are automatically purged and emitted as `TaskStatus.canceled`. To minimize storage overhead, expiration checks run periodically (once every 100 store accesses).
* **Paused prerequisites**: A paused prerequisite (`TaskStatus.paused`) does not count as finished; waiting dependent tasks remain queued until that prerequisite resumes and reaches a final state (or are canceled/expired).
* **Not supported for `ParallelDownloadTask`**: Because a `ParallelDownloadTask` fans out internally into chunk subtasks, dependency options should be placed on top-level tasks rather than individual parallel subtasks.

### Authorization

The `Auth` object (which can be set as the `auth` property in `TaskOptions`) contains several properties that can optionally be set:
* `accessToken`: the token created by your auth mechanism to provide access.  It is typically passed as part of a request in the `Authorization` header, but different mechanisms exist
* `accessHeaders`: the headers specific to authorization. In these headers, the template `{accessToken}` will be replaced by the actual `accessToken` property, so a common value would be `{'Authorization': 'Bearer {accessToken}'}`
* `accessQueryParams`: the query parameters specific to authorization. In these headers, the template `{accessToken}` will be replaced by the actual `accessToken` property
* `accessTokenExpiryTime`: the time at which the `accessToken` will expire.
* `refreshToken`, `refreshHeaders` and `refreshQueryParams` are similar to those for access (the template `{refreshToken}` will be replaced with the actual `refreshToken`)
* `refreshUrl`: url to use for refresh, including query parameters not related to the auth tokens
* `onAuth`: callback that will be called when token refresh is required

The downloader uses the `auth` object on the native side as follows:
* Just before the task starts, we check the `accessTokenExpiryTime`
* If it is close to this time, the downloader will call the `onAuth` callback (your code) to refresh the access token
  - A `defaultOnAuth` function is included that calls `auth.refreshAccessToken` using a common approach, but use your own `onAuth` callback if your auth mechanism differs
  - The `Task` returned by the `onAuth` call can change the `Auth` object itself (e.g. replace the `accessToken` with a refreshed one) and those values will be used to construct the task's request
* The `Task` request is built as follows:
  - Start with the headers and query parameters of the original task. You should have all headers and query parameters that are not related to authentication here
  - Add or replace every header and query parameter from the `accessHeaders` and `accessQueryParams` to the task's headers and query parameters, substituting the templates for `accessToken` and `refreshToken`
  - Construct the task's server request using these merged headers and query parameters

A typical way to construct a task with authorization and default `onAuth` refresh approach then is:
```dart
final auth = Auth(
    accessToken: 'initialAccessToken',
    accessHeaders: {'Authorization': 'Bearer {accessToken}'},
    refreshToken: 'initialRefreshToken',
    refreshUrl: 'https://your.server/refresh_endpoint',
    accessTokenExpiryTime: DateTime.now()
            .add(const Duration(minutes: 10)), // typically extracted from token
    onAuth: defaultOnAuth // to use typical default callback
);
final task = DownloadTask(
    url: 'https://your.server/download_endpoint',
    urlQueryParameters: {'param1': 'value1'},
    headers: {'Header1': 'value2'},
    filename: 'my_file.txt',
    options: TaskOptions(auth: auth));
```

There are limitations to the auth functionality, as the original task is not updated on the Dart side. For example, if a token refresh was performed and subsequently the task is paused, the resumed task with have the original accessToken and expiry time and will therefore trigger another token refresh.

__NOTE:__ The callback functionality is experimental for now, and its behavior may change without warning in future updates. Please provide feedback on callbacks.
