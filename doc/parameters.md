# Optional Parameters

The `DownloadTask`, `UploadTask` and `Request` objects all take several optional parameters that define how the task will be executed. Note that a `Task` is a subclass of `Request`, and both `DownloadTask` and `UploadTask` are subclasses of `Task`, so what applies to a `Request` or `Task` will also apply to a `DownloadTask` and `UploadTask`.

---

## 1. Smart Hints & Transfer Configuration

### `transferHints`
Pass a `Set<TransferHint>` to auto-tune task properties based on intent:
- `TransferHint.userInitiated`: Sets `priority: 0` (activates Android 14+ UIDT & iOS max priority) and enables `allowPause: true`.
- `TransferHint.largeFile`: Enables `allowPause: true` to survive Android 9-minute execution timeouts via automatic pause/resume cycles.
- `TransferHint.smallFile`: Sets `updates: Updates.status` to minimize MethodChannel message traffic.
- `TransferHint.lowPriority`: Sets `priority: 10` for non-urgent background syncs.
- `TransferHint.useSuggestedFilename`: Sets `filename: DownloadTask.suggestedFilename` (`'?'`) to extract the filename from the server `Content-Disposition` header.
- `TransferHint.binaryUpload`: For `UploadTask`, sends raw file bytes directly in the HTTP body (sets `post: 'binary'`).
- `TransferHint.unreliableNetwork`: Tuned for flaky/unreliable connections (e.g., in-flight Wi-Fi or congested cellular); sets `retries: 5` if `retries` is `0` and attaches `RetryConfig.unreliableNetwork()` for progress-aware retry refills and jittered backoff.

### `notificationConfig`
Associate a [`TaskNotificationConfig`](notifications.md) directly with an individual task:
```dart
final task = DownloadTask(
  url: 'https://example.com/asset.zip',
  notificationConfig: TaskNotificationConfig(
    running: TaskNotification('Downloading', '{displayName}'),
    complete: TaskNotification('Complete', '{displayName} ready!'),
    progressBar: true,
  ),
);
```

### `stallTimeout`
Set a `Duration` timeout for network activity. If an active transfer makes no progress for this duration while the app is in the foreground, the stall watchdog will kick or resume the transfer:
```dart
final task = DownloadTask(
  url: 'https://example.com/stream.bin',
  stallTimeout: Duration(seconds: 30),
);
```

---

## 2. General Request & Task Parameters

### `urlQueryParameters`
If provided, these parameters (`Map<String, String>`) will be appended to the URL as query parameters. Both `url` and `urlQueryParameters` must be properly URL-encoded.

### `headers`
Optionally, `headers` can be added to a `Request` or `Task` to pass authentication tokens, cookies, or custom HTTP headers.

### `httpRequestMethod`
The HTTP request method used (e.g. GET, POST, PUT, DELETE, PATCH). Defaults to GET for downloads and POST for uploads and data tasks with bodies.

### `post`
For downloads, if the server requires a POST request, set `post` to a `String` or `Uint8List` representing the POST body.
For uploads, setting `post: 'binary'` initiates a raw binary body upload instead of multipart.

### `retries`
To schedule automatic retries with exponential backoff on network failures, set `retries` (integer from 1 to 10). Failed tasks that can resume will attempt to resume rather than restart from scratch.

### `RetryConfig` (`TaskOptions.retryConfig`)
For long resumable transfers over flaky or unreliable connections (across Dart/Desktop, Android, and iOS), attach an opt-in `RetryConfig` via `TaskOptions.retryConfig` (or use `TransferHint.unreliableNetwork`) to enable progress-aware retry refills and configurable backoff. `RetryConfig` never overrides `task.retries == 0`.

| Field | Default | Description |
| :--- | :--- | :--- |
| `resetRetriesOnProgress` | `true` | Refills consecutive retries back to `task.retries` and resets backoff to `firstRetryDelay` when a failed resumable transfer adds at least `minProgressBytes` of verified durable bytes past its high-water mark. |
| `minProgressBytes` | `1 << 20` (1 MB) | Minimum net new durable bytes required beyond the previous high-water mark to trigger a retry refill. |
| `maxTotalRetries` | `25` | Hard cap on total retries for a single task across all refills. |
| `firstRetryDelay` | `Duration(seconds: 2)` | Delay before the first retry (and after any progress-triggered refill). |
| `maxRetryDelay` | `Duration(seconds: 512)` | Maximum backoff delay cap for consecutive failures without progress. |
| `jitter` | `0.0` | Fractional jitter (`±jitter`) applied to backoff delays (valid range `0.0`–`0.5`). |

The preset `RetryConfig.unreliableNetwork()` configures `resetRetriesOnProgress: true`, `minProgressBytes: 1 << 20` (1 MB), `maxTotalRetries: 30`, `firstRetryDelay: Duration(seconds: 2)`, `maxRetryDelay: Duration(seconds: 512)`, and `jitter: 0.2`.

```dart
// Option A: Use the TransferHint preset (also sets retries to 5 if 0)
final task = DownloadTask(
  url: 'https://example.com/large_video.mp4',
  transferHints: {TransferHint.largeFile, TransferHint.unreliableNetwork},
);

// Option B: Custom RetryConfig via TaskOptions
final customTask = DownloadTask(
  url: 'https://example.com/large_video.mp4',
  retries: 4,
  options: const TaskOptions(
    retryConfig: RetryConfig(
      minProgressBytes: 512 * 1024,
      maxTotalRetries: 20,
      firstRetryDelay: Duration(seconds: 3),
      maxRetryDelay: Duration(minutes: 5),
      jitter: 0.25,
    ),
  ),
);
```

---

## 3. Background Execution Parameters

### `requiresWiFi`
When `true`, the task will only run over WiFi or unmetered connections. If WiFi is lost or unavailable, the transfer will be automatically held until WiFi returns.

On Android and iOS only: If the `requiresWiFi` field of a `Task` is set to true, the task is restricted to non-metered / non-cellular connections. By default `requiresWiFi` is false, and downloads/uploads will use cellular or metered networks if available, which may incur cost. Note that every task requires a working internet connection: local server connections that do not reach the internet may not work.

The exact behavior of `requiresWiFi` differs between platforms:
* **Android**: On Android 9 (API 28) and newer, `requiresWiFi` enforces a true Wi-Fi requirement using a `NetworkRequest` constraint requiring Wi-Fi transport (`TRANSPORT_WIFI`) and internet connectivity (`NET_CAPABILITY_INTERNET`). This ensures the task will only run on Wi-Fi and will not execute over cellular connections, even if the cellular network is reported as unmetered by the carrier. VPN connections running over Wi-Fi are allowed; VPN connections over cellular are not. On older Android versions (below API 28), it falls back to requiring an unmetered network connection constraint (`NETWORK_TYPE_UNMETERED`).
* **iOS**: `requiresWiFi` disables cellular access (`allowsCellularAccess = false`). This means the task will run on any non-cellular connection (Wi-Fi or Ethernet), even if the Wi-Fi network is a mobile hotspot or metered. It will **not** run over cellular data connections.

### `priority`
Ranges from 0 (highest) to 10 (lowest), default 5.
- On iOS and Desktop, all priority levels are supported natively.
- On Android, priority < 5 is treated as expedited (subject to a 2-minute execution limit vs 9 minutes for standard tasks). If priority is 0, has an associated notification, and runs on Android 14+, the downloader uses the User Initiated Data Transfer (UIDT) service, removing the background execution time limit. Note that using UIDT requires the `android.permission.RUN_USER_INITIATED_JOBS` permission in your app's `AndroidManifest.xml` (if missing, it automatically falls back to normal operation).

To use UIDT on Android 14+, declare the following in `android/app/src/main/AndroidManifest.xml`:
```xml
<uses-permission android:name="android.permission.RUN_USER_INITIATED_JOBS" />

<service
    android:name="com.bbflight.background_downloader.UIDTJobService"
    android:permission="android.permission.BIND_JOB_SERVICE"
    android:exported="true"
    android:foregroundServiceType="dataSync" />
```

> [!NOTE]
> When an app is in the background, Android 14+ may disallow scheduling new UIDT jobs, causing the downloader to fall back to WorkManager. If you also use `Config.runInForeground`, ensure your `AndroidManifest.xml` includes `androidx.work.impl.foreground.SystemForegroundService` with `android:foregroundServiceType="dataSync"` as described in [CONFIG.md](CONFIG.md#android-run-task-in-foreground).

### `allowPause`
When `true`, enables manual pausing via `transfer.pause()` or `FileDownloader().pause(task)`, and allows the downloader to recover and resume interrupted downloads when connectivity changes.

### `metaData` and `displayName`
Arbitrary strings attached to the task for application tracking, accessible in callbacks and expandable in notifications using `{metaData}` and `{displayName}`.

---

## 4. UploadTask Specifics

### `fileField`
The form field name for the uploaded file in multipart uploads (defaults to `"file"`).

### `mimeType`
The MIME type of the uploaded file. If omitted, derived from the file extension.

### `fields`
Form fields (`Map<String, String>`) sent alongside the file in multipart requests.
