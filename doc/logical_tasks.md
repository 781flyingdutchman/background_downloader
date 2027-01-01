# Logical Tasks & Protocol Extensions

`LogicalTask` lets you extend `background_downloader` with multi-step transfer protocols and background jobs **purely in Dart**, without writing any Kotlin or Swift code.

## Contents

1. [How `LogicalTask` Works](#1-how-logicaltask-works)
2. [Implementing a Custom `LogicalTask` Protocol](#2-implementing-a-custom-logicaltask-protocol)
3. [Bundled Download Protocols (Opt-In)](#3-bundled-download-protocols-opt-in)
   * [3.1 HLS (`.m3u8`) Streams](#31-hls-m3u8-streams)
   * [3.2 MPEG-DASH (`.mpd`) Streams](#32-mpeg-dash-mpd-streams)
4. [Bundled Upload Protocols (Opt-In)](#4-bundled-upload-protocols-opt-in)
   * [4.1 TUS (`1.0.0`) Resumable Uploads](#41-tus-100-resumable-uploads)
   * [4.2 AWS S3 & S3-Compatible Multipart Uploads](#42-aws-s3--s3-compatible-multipart-uploads)
   * [4.3 Google Cloud Storage Resumable Uploads](#43-google-cloud-storage-resumable-uploads)
5. [Scheduled & Background Dart Callbacks (`CallbackTask`)](#5-scheduled--background-dart-callbacks-callbacktask)
6. [Core API Reference & Background Execution](#6-core-api-reference--background-execution)

---

## 1. How `LogicalTask` Works

A `LogicalTask` is a protocol-agnostic parent task that separates **protocol orchestration** from **OS-managed network execution**:

* **Dart owns protocol logic** via a registered `LogicalTaskHandler` (fetching or parsing manifests, negotiating upload sessions, slicing chunks, reacting to HTTP responses such as `308 Resume Incomplete` or expired pre-signed URLs, and stitching or cleaning up outputs).
* **Native / Desktop owns execution** of all child sub-tasks (`DownloadTask`, `UploadTask`, `DataTask`, etc.), including background scheduling, `HoldingQueue` concurrency, automatic native retries with exponential backoff, weighted progress aggregation, system notifications, and waking a headless background Dart isolate when the app is suspended or killed on iOS or Android.
* **Unified caller API**: Callers interact with any `LogicalTask` just like a regular `Task`—through [`FileDownloader().transfers.start`](transfers.md), `FileDownloader().enqueue`, `pause`, `resume`, `cancel`, notifications, and database tracking.

### Execution Lifecycle

1. **Registration**: At startup, you register a top-level or static `@pragma('vm:entry-point')` factory for your `protocol` string (for bundled protocols, call e.g. `await registerTusLogicalTaskHandler()`).
2. **Start (`onStart`)**: Once the parent `LogicalTask` passes any `earliestStartTime` or `startAfterTaskIds` dependencies and emits `TaskStatus.running`, the engine calls your handler's `onStart(context)`, passing a persistent `context.state` map and an isolated `context.workingDirectory`.
3. **Sub-Task Loop (`onSubTaskStatusUpdate`)**: Your handler returns a `LogicalTaskResponse` asking the engine to enqueue one or more child `Task`s. The native/desktop engine runs those HTTP transfers in the background (retrying transient failures natively if configured), computes weighted parent progress in-process, and wakes Dart's `onSubTaskStatusUpdate(context, update)` when a sub-task finishes or pauses.
4. **Completion or Failure**: When the final step finishes, your handler returns `LogicalTaskResponse.complete(...)` or `LogicalTaskResponse.fail(...)`, emits the final parent `TaskStatusUpdate`, updates notifications, and automatically cleans up `context.state` and `context.workingDirectory`.

> [!NOTE]
> **Opt-in imports:** Each bundled protocol (`hls.dart`, `dash.dart`, `tus.dart`, `s3.dart`, `gcs.dart`, `callback_task.dart`) lives in its own library entry point rather than `package:background_downloader/background_downloader.dart`, so apps that do not import a protocol don't include its code.

---

## 2. Implementing a Custom `LogicalTask` Protocol

You can implement your own protocol handler by subclassing `LogicalTaskHandler`, exposing a top-level or static factory marked `@pragma('vm:entry-point')`, and registering it with `FileDownloader().registerLogicalTaskHandler`.

### Step 1: Implement `LogicalTaskHandler`

```dart
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:path/path.dart' as p;

const customSplitProtocol = 'two_part_merge';

@pragma('vm:entry-point')
LogicalTaskHandler twoPartHandlerFactory() => TwoPartMergeHandler();

final class TwoPartMergeHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    context.state['phase'] = 1;
    final part1 = DownloadTask(
      taskId: '${context.task.taskId}_part1',
      url: context.task.protocolData['part1Url'] as String,
      filename: 'part1.bin',
      baseDirectory: BaseDirectory.applicationSupport,
      directory: context.workingDirectoryRelativePath,
      updates: Updates.statusAndProgress,
      retries: 2,
      priority: context.task.priority,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(part1, progressWeight: 0.5)],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async =>
      switch (update.status) {
        .complete when context.state['phase'] == 1 => _enqueuePart2(context),
        .complete => _mergeParts(context),
        .failed || .notFound || .canceled => LogicalTaskResponse.fail(
          context.task,
          update.exception ?? TaskException('Sub-task failed: ${update.status}'),
        ),
        .paused || .enqueued || .running || .waitingToRetry =>
          const LogicalTaskResponse(),
      };

  Future<LogicalTaskResponse> _enqueuePart2(LogicalTaskContext context) async {
    context.state['phase'] = 2;
    final part2 = DownloadTask(
      taskId: '${context.task.taskId}_part2',
      url: context.task.protocolData['part2Url'] as String,
      filename: 'part2.bin',
      baseDirectory: BaseDirectory.applicationSupport,
      directory: context.workingDirectoryRelativePath,
      updates: Updates.statusAndProgress,
      retries: 2,
      priority: context.task.priority,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(part2, progressWeight: 0.5)],
    );
  }

  Future<LogicalTaskResponse> _mergeParts(LogicalTaskContext context) async {
    final part1 = File(p.join(context.workingDirectory.path, 'part1.bin'));
    final part2 = File(p.join(context.workingDirectory.path, 'part2.bin'));
    final destination = File(context.filePath(context.task));
    await destination.parent.create(recursive: true);

    final sink = destination.openWrite();
    try {
      await sink.addStream(part1.openRead());
      await sink.addStream(part2.openRead());
      await sink.flush();
    } finally {
      await sink.close();
    }
    return const LogicalTaskResponse(
      status: TaskStatus.complete,
      progress: 1.0,
    );
  }
}
```

### Step 2: Register and Execute the `LogicalTask`

```dart
await FileDownloader().registerLogicalTaskHandler(
  protocol: customSplitProtocol,
  factory: twoPartHandlerFactory,
);

final task = LogicalTask(
  protocol: customSplitProtocol,
  protocolData: {
    'part1Url': 'https://example.com/archive.part1',
    'part2Url': 'https://example.com/archive.part2',
  },
  filename: 'archive.bin',
  updates: Updates.statusAndProgress,
  allowPause: true,
);

final transfer = await FileDownloader().transfers.start(task);
final mergedFile = await transfer.file;
```

---

## 3. Bundled Download Protocols (Opt-In)

### 3.1 HLS (`.m3u8`) Streams

`background_downloader` ships with built-in, opt-in HLS (`.m3u8`) support implemented on top of `LogicalTask`. Import `package:background_downloader/hls.dart`.

#### Complete HLS Download Example

```dart
import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/hls.dart';

Future<void> downloadHlsVideo() async {
  // 1. Register the built-in HLS LogicalTaskHandler during app startup
  await registerHlsLogicalTaskHandler();

  // 2. Activate database tracking (recommended for the Transfer API)
  await FileDownloader().start(autoCleanDatabase: true);

  // 3. Create an HlsDownloadTask (a LogicalTask for the 'hls' protocol)
  final task = HlsDownloadTask.create(
    url: 'https://example.com/streams/master.m3u8',
    filename: 'video.m3u8',
    directory: 'hls/sample_video', // give each localPlaylist task its own directory
    variantSelection: HlsVariantSelection.highestBandwidth,
    preferredAudioLanguage: 'en',
    subtitleSelection: HlsSubtitleSelection.selectedLanguages,
    subtitleLanguages: const ['en', 'es'],
    maxConcurrentSegments: 4,
    outputMode: HlsOutputMode.localPlaylist,
    subTaskRetries: 2,
    allowPause: true,
    updates: Updates.statusAndProgress,
    headers: {'Authorization': 'Bearer <token>'},
  );

  // 4. Start the transfer and track progress/completion
  final transfer = await FileDownloader().transfers.start(task);

  transfer.progressNotifier.addListener(() {
    print('HLS progress: ${(transfer.progressNotifier.value * 100).toStringAsFixed(1)}%');
  });

  // Pause, resume, or cancel at any time:
  // await transfer.pause();
  // await transfer.resume();
  // await transfer.cancel();

  // 5. Await the finished output file
  final file = await transfer.file;
  print('HLS download complete at: ${file.path}');
}
```

You can also run an `HlsDownloadTask` directly with `FileDownloader().execute` or enqueue it centrally:

```dart
final result = await FileDownloader().execute(
  task,
  onProgress: (progress) => print('Progress: ${(progress * 100).toStringAsFixed(1)}%'),
  onStatus: (status) => print('Status: $status'),
);

if (result.status == TaskStatus.complete) {
  final filePath = await result.task.filePath();
  print('Saved to $filePath');
}
```

#### Output Modes (`HlsOutputMode`)

| Mode | Behavior | Recommended `filename` |
| :--- | :--- | :--- |
| `HlsOutputMode.localPlaylist` *(default)* | Downloads the selected variant's segments, `#EXT-X-KEY` keys, `#EXT-X-MAP` init sections, and any selected `#EXT-X-MEDIA` demuxed audio or subtitle renditions into the task's destination directory (named with the destination filename stem). When separate audio, subtitle renditions, or `CLOSED-CAPTIONS` declarations are present in a master playlist, writes a rewritten local Master Playlist at `filename` pointing to rewritten child `.m3u8` playlists; otherwise writes a single rewritten Media Playlist. | `'video.m3u8'` inside a dedicated `directory` (e.g. `'hls/video_1'`) |
| `HlsOutputMode.stitchSegments` | Concatenates the initialization section (if present) and all segments of a single muxed, unencrypted track into one media file at the task's destination path. Encrypted streams (`#EXT-X-KEY` with `METHOD != NONE`), streams with separate demuxed audio renditions, and subtitle renditions cannot be stitched without muxing/decryption and fail cleanly—use `HlsOutputMode.localPlaylist`. | `'video.mp4'` or `'video.ts'` |

#### Variant, Audio & Subtitle Selection

When `url` points to an HLS master playlist:
* **`variantSelection`** (`HlsVariantSelection`):
  * `HlsVariantSelection.highestBandwidth` *(default)*: Picks the variant with the highest `BANDWIDTH`.
  * `HlsVariantSelection.lowestBandwidth`: Picks the variant with the lowest `BANDWIDTH`.
  * `HlsVariantSelection.closestBandwidth`: Picks the variant whose `BANDWIDTH` is closest to `targetBandwidth`.
* **`preferredAudioLanguage`**: Optional BCP-47 language tag (e.g. `'en'`, `'es-MX'`) used when the selected variant references an `#EXT-X-MEDIA:TYPE=AUDIO` group. Supports exact and primary-subtag matching and falls back to `DEFAULT=YES`, `AUTOSELECT=YES`, or the first candidate. If the selected audio rendition has an external `URI`, its media playlist and segments are downloaded alongside the video.
* **`subtitleSelection`** (`HlsSubtitleSelection`) & **`subtitleLanguages`**: Controls `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions (WebVTT or fMP4/IMSC1) in the selected variant's `SUBTITLES` group:
  * `HlsSubtitleSelection.defaultOnly` *(default in `localPlaylist` mode when `subtitleLanguages` is omitted)*: Downloads `DEFAULT=YES` subtitle renditions plus `FORCED=YES` renditions matching the active audio language.
  * `HlsSubtitleSelection.selectedLanguages` *(automatically chosen when non-empty `subtitleLanguages` is provided)*: Downloads subtitle renditions matching `subtitleLanguages` (exact or primary-subtag match).
  * `HlsSubtitleSelection.all`: Downloads every subtitle rendition with a `URI` in the variant's `SUBTITLES` group.
  * `HlsSubtitleSelection.none` *(default in `stitchSegments` mode when omitted)*: Skips downloading separate subtitle renditions.
* **`CLOSED-CAPTIONS`**: In-band CEA-608/708 closed captions (`#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS`) live inside the video segments and are preserved in the rewritten local Master Playlist without extra downloads.

> [!TIP]
> **External sidecar subtitles (`.vtt` / `.srt` outside the `.m3u8`):** If your backend supplies external subtitle URLs separately from the `.m3u8` manifest, download them together with your `HlsDownloadTask` into the same `directory` using [`FileDownloader().transfers.startAll`](transfers.md#batch-transfers-transfersstartall) or `enqueueAll([hlsTask, subtitleTask])`.

Additional `HlsDownloadTask.create` options:
* `maxConcurrentSegments`: Sliding concurrency window for media playlists and segment downloads (default `4`, clamped to `1..16`).
* `subTaskRetries`: Native auto-retry count applied to each manifest, playlist, key, init, and segment sub-task (default `2`).
* `allowLivePlaylist`: Whether playlists without `#EXT-X-ENDLIST` are allowed (default `false`, which fails cleanly on live streams).
* Supports VOD master & media playlists, `#EXT-X-KEY`, `#EXT-X-MAP`, `#EXT-X-BYTERANGE`, and weighted progress reporting.

---

### 3.2 MPEG-DASH (`.mpd`) Streams

`background_downloader` also ships with zero-dependency, opt-in MPEG-DASH (`.mpd`) support implemented on top of `LogicalTask`. Import `package:background_downloader/dash.dart`.

#### Complete MPEG-DASH Download Example

```dart
import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/dash.dart';

Future<void> downloadDashVideo() async {
  // 1. Register the built-in DASH LogicalTaskHandler during app startup
  await registerDashLogicalTaskHandler();

  // 2. Activate database tracking (recommended for the Transfer API)
  await FileDownloader().start(autoCleanDatabase: true);

  // 3. Create a DashDownloadTask (a LogicalTask for the 'dash' protocol)
  final task = DashDownloadTask.create(
    url: 'https://example.com/streams/manifest.mpd',
    filename: 'movie.mpd',
    directory: 'dash/sample_movie', // give each localManifest task its own directory
    trackSelection: DashTrackSelection.videoAndAudio,
    representationSelection: DashRepresentationSelection.highestBandwidth,
    preferredAudioLanguage: 'en',
    maxConcurrentSegments: 4,
    outputMode: DashOutputMode.localManifest,
    subTaskRetries: 2,
    allowPause: true,
    updates: Updates.statusAndProgress,
    headers: {'Authorization': 'Bearer <token>'},
  );

  // 4. Start the transfer and track progress/completion
  final transfer = await FileDownloader().transfers.start(task);

  transfer.progressNotifier.addListener(() {
    print('DASH progress: ${(transfer.progressNotifier.value * 100).toStringAsFixed(1)}%');
  });

  // 5. Await the finished output file
  final file = await transfer.file;
  print('DASH download complete at: ${file.path}');
}
```

#### Output Modes (`DashOutputMode`) & Track Selection (`DashTrackSelection`)

| Output Mode | Behavior | Recommended `filename` |
| :--- | :--- | :--- |
| `DashOutputMode.localManifest` *(default)* | Downloads the initialization segment (if any) and media segments for every selected track into the destination directory (named with the destination filename stem) and writes a self-contained static `.mpd` manifest (`<SegmentList>` + `<SegmentTimeline>`) referencing those local files. | `'movie.mpd'` inside a dedicated `directory` (e.g. `'dash/movie_1'`) |
| `DashOutputMode.stitchSegments` | Concatenates the initialization segment (if present) and all media segments of a single unencrypted track into one file at the task's destination path. Encrypted streams (`<ContentProtection>`) and multi-track selections (`videoAndAudio` with both video and audio) cannot be stitched directly and fail cleanly—use `localManifest`, `DashTrackSelection.videoOnly`, or `DashTrackSelection.audioOnly`. | `'video.mp4'` or `'audio.m4a'` |

* **`trackSelection`** (`DashTrackSelection`):
  * `.videoAndAudio` *(default)*: Downloads both the primary video and primary audio adaptation sets (or whichever single track exists).
  * `.videoOnly`: Downloads only the primary video track.
  * `.audioOnly`: Downloads only the primary audio track.
* **`preferredAudioLanguage`**: Optional ISO language code (e.g. `'en'`, `'es'`) used to pick the matching audio `<AdaptationSet>`.
* **`representationSelection`** (`DashRepresentationSelection`): `.highestBandwidth` *(default)*, `.lowestBandwidth`, or `.closestBandwidth` (paired with `targetBandwidth`).
* **Supported MPD features**: ISO/IEC 23009-1 static VOD presentations using `<SegmentTemplate>` (`$RepresentationID$`, `$Bandwidth$`, `$Number$`, `$Time$`, width formatters like `%04d`), `<SegmentTimeline>` (`t`, `d`, `r`, including `r="-1"`), `<SegmentList>` (including byte `range` / `mediaRange`), `<SegmentBase>` / single-file `<BaseURL>`, hierarchical `<BaseURL>` inheritance, `maxConcurrentSegments` (`1..16`), `subTaskRetries`, duration-weighted progress, and rejecting `type="dynamic"` live manifests by default (`allowDynamicManifest: false`).

---

## 4. Bundled Upload Protocols (Opt-In)

### 4.1 TUS (`1.0.0`) Resumable Uploads

`background_downloader` ships with built-in, opt-in **TUS (`1.0.0`)** resumable upload support implemented on top of `LogicalTask` (using `POST` creation, chunked `PATCH` uploads, and `HEAD` offset recovery). Import `package:background_downloader/tus.dart`.

#### Complete TUS Upload Example

```dart
import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/tus.dart';

Future<void> uploadViaTus() async {
  // 1. Register the built-in TUS LogicalTaskHandler at app startup
  await registerTusLogicalTaskHandler();

  // 2. Activate database tracking (recommended for the Transfer API)
  await FileDownloader().start(autoCleanDatabase: true);

  // 3. Create a TusUploadTask
  final task = TusUploadTask.create(
    url: 'https://tusd.tusdemo.net/files/',
    filename: 'video.mp4',
    chunkSize: 5 * 1024 * 1024, // 5 MiB chunks
    uploadMetadata: {'filename': 'video.mp4'},
    subTaskRetries: 2,
    allowPause: true,
    updates: Updates.statusAndProgress,
  );

  final transfer = await FileDownloader().transfers.start(task);
  final result = await transfer.result;
  print('TUS upload finished (${result.status}) at ${result.responseHeaders?['location']}');
}
```

* Set `createUpload: false` when `url` already points to an existing TUS upload resource; the handler starts with `HEAD` to query the server's `Upload-Offset` and resumes from that byte.
* Attach `TaskOptions(auth: ...)` or `TaskOptions(onTaskStart: ...)` to forward authentication/token refresh onto every `POST`, `HEAD`, and `PATCH` sub-task.

---

### 4.2 AWS S3 & S3-Compatible Multipart Uploads

`background_downloader` ships with built-in, opt-in **AWS S3 Multipart Upload** support (compatible with S3, Cloudflare R2, MinIO, DigitalOcean Spaces, Backblaze B2, and GCS XML Interop). Import `package:background_downloader/s3.dart`.

#### Complete S3 Multipart Example (with Pre-Signed URL Re-Signing)

```dart
import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/s3.dart';

@pragma('vm:entry-point')
Future<Task?> signS3SubTask(Task task) async {
  final meta = S3SubTaskMeta.tryParse(task.metaData);
  if (meta == null) return null;

  // Fetch or compute a fresh pre-signed URL for initiate, uploadPart, or complete.
  // Called before each sub-task starts AND before every retry (e.g., if a URL expired with 403);
  // inspect meta.attempt (1 on initial try, > 1 on retries) if needed.
  final freshUrl = await fetchPresignedUrlFromBackend(
    phase: meta.phase,
    uploadId: meta.uploadId,
    partNumber: meta.partNumber,
  );
  return task.copyWith(url: freshUrl);
}

Future<void> uploadToS3() async {
  await registerS3LogicalTaskHandler();
  await FileDownloader().start(autoCleanDatabase: true);

  final task = S3MultipartUploadTask.create(
    url: 'https://my-bucket.s3.us-east-1.amazonaws.com/uploads/video.mp4',
    filename: 'video.mp4',
    partSize: 5 * 1024 * 1024, // S3 requires >= 5 MiB per part (except the last)
    maxConcurrentParts: 4,
    subTaskRetries: 2,
    options: TaskOptions(onTaskStart: signS3SubTask),
  );

  final transfer = await FileDownloader().transfers.start(task);
  final result = await transfer.result;
  print('S3 multipart upload complete: ${result.status}');
}
```

* **Backend-coordinated mode**: If your backend initiates/completes the multipart upload itself, pass `uploadId`, `partUrls`, and `completeUpload: false`; on completion, `result.responseBody` contains JSON `{"uploadId": ..., "parts": [{"partNumber": 1, "eTag": "..."}]}`.

---

### 4.3 Google Cloud Storage Resumable Uploads

`background_downloader` ships with built-in, opt-in **Google Cloud Storage (GCS) Resumable Upload** support in pure Dart (handling GCS `308 Resume Incomplete` responses and `Range` headers). Import `package:background_downloader/gcs.dart`.

#### Complete GCS Resumable Upload Example

```dart
import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/gcs.dart';

Future<void> uploadToGcs() async {
  await registerGcsLogicalTaskHandler();
  await FileDownloader().start(autoCleanDatabase: true);

  final task = GcsUploadTask.create(
    url: 'https://storage.googleapis.com/upload/storage/v1/b/my-bucket/o?uploadType=resumable&name=video.mp4',
    filename: 'video.mp4',
    chunkSize: 5 * 1024 * 1024, // Must be a multiple of 256 KiB (262144 bytes) on live GCS
    contentType: 'video/mp4',
    objectMetadata: {'cacheControl': 'public, max-age=3600'},
    options: TaskOptions(
      auth: Auth(
        accessToken: '<initial-oauth-token>',
        accessHeaders: {'Authorization': 'Bearer {accessToken}'},
        // Optional refresh config for the initial POST session creation
      ),
    ),
  );

  final transfer = await FileDownloader().transfers.start(task);
  final result = await transfer.result;
  print('GCS object metadata JSON: ${result.responseBody}');
}
```

* Set `isSessionUri: true` if your backend already initiated the GCS resumable session and handed the app the `sessionUri`.
* Against live Google Cloud Storage, intermediate `chunkSize` values must be a multiple of **256 KiB** (`262144` bytes).

---

## 5. Scheduled & Background Dart Callbacks (`CallbackTask`)

Unlike the streaming and upload protocols above, `CallbackTask` is a generic `LogicalTask` implementation—not a network transfer protocol—designed to run an arbitrary top-level or static Dart function immediately in the background, at or after a scheduled `earliestStartTime`, or chained after other tasks (`startAfterTaskIds`). It spawns no download or upload sub-tasks and returns results directly to your app. Import `package:background_downloader/callback_task.dart`.

### Complete `CallbackTask` Example

```dart
import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/callback_task.dart';

// 1. Define a top-level (or static) callback annotated with @pragma('vm:entry-point')
@pragma('vm:entry-point')
Future<TaskStatusUpdate?> runScheduledJob(LogicalTaskContext context) async {
  final data = CallbackTask.dataOf(context);
  final jobId = data['jobId'] as String? ?? 'unknown';

  // Perform short-lived work (must finish within iOS ~30s background wake-up budget)
  final summary = await performCleanup(jobId);

  // Return null to complete with TaskStatus.complete, or return a final
  // TaskStatusUpdate to pass responseBody / headers / statusCode back to the app.
  return TaskStatusUpdate(
    context.task,
    TaskStatus.complete,
    null,
    summary,
  );
}

Future<void> scheduleCallbackJob() async {
  // 2. Register the built-in CallbackTask handler at startup.
  //    Pass registerPlugins: true if your callback uses other Flutter plugins
  //    when running in a background/headless isolate.
  await registerCallbackLogicalTaskHandler(registerPlugins: true);

  // 3. Activate database tracking (recommended for the Transfer API)
  await FileDownloader().start(autoCleanDatabase: true);

  // 4. Create and start (or enqueue) a CallbackTask
  final task = CallbackTask.create(
    callback: runScheduledJob,
    earliestStartTime: DateTime.now().add(const Duration(minutes: 30)),
    data: const {'jobId': 'cleanup-1'},
    displayName: 'Scheduled Cleanup',
    updates: Updates.statusAndProgress,
  );

  // Await completion directly without polling—even if the callback ran in a
  // background isolate, responseBody is delivered back to the main app:
  final transfer = await FileDownloader().transfers.start(task);
  final result = await transfer.result;
  print('Callback finished (${result.status}): ${result.responseBody}');
}
```

You can also run a `CallbackTask` with `FileDownloader().enqueue(task)` (listening via `FileDownloader().updates` or group callbacks) or `FileDownloader().execute(task)`.

### How the `'callback'` Protocol Works

1. **`CallbackTask.create`** converts your `callback` function into a `CallbackHandle` raw handle via `PluginUtilities.getCallbackHandle` (requiring a top-level or static `@pragma('vm:entry-point')` function) and stores it alongside your optional JSON-encodable `data` map in `LogicalTask.protocolData` under `protocol: callbackProtocol` (`'callback'`). If `earliestStartTime` is supplied, it is stored in `TaskOptions.earliestStartTime`.
2. **Enqueuing & Scheduling**: When enqueued, `TaskStatus.enqueued` is emitted immediately. If `earliestStartTime` is in the future, the task stays in `TaskStatus.enqueued` until the platform triggers it:
   * **Android**: `WorkManager` `DelayedWakeWorker` with `initialDelay` (survives app kills and reboots).
   * **iOS**: A zero-byte sentinel `URLSessionDownloadTask` with `earliestBeginDate` that triggers `willBeginDelayedRequest` and is immediately canceled before transferring any bytes.
   * **Desktop**: An in-process Dart `Timer` while the app process remains running.
3. **Execution (`onStart`)**: Right before `CallbackLogicalTaskHandler.onStart(context)` resolves and invokes your `CallbackTaskFunction`, the engine emits `TaskStatus.running`.
4. **Finalization**: Because no child sub-tasks are spawned, returning from your callback immediately finalizes the `LogicalTask`, emits progress `1.0` (on completion) and the final `TaskStatusUpdate` (including any `responseBody`, `responseHeaders`, `responseStatusCode`, or `exception`), updates any notification, and cleans up persisted state.

### Return Value & Outcome Behavior

| `CallbackTaskFunction` Return / Outcome | Resulting Parent `TaskStatus` | Notes |
| :--- | :--- | :--- |
| `null` | `TaskStatus.complete` | Emits progress `1.0` and completes cleanly |
| Final `TaskStatusUpdate` (`complete`, `notFound`, `failed`, `canceled`) | Matches `update.status` | Preserves `responseBody`, `responseHeaders`, `responseStatusCode`, and `exception` |
| Non-final `TaskStatusUpdate` (`enqueued`, `running`, `paused`, `waitingToRetry`) | `TaskStatus.failed` | Converted to a `TaskException` so the task never stalls in a non-final state |
| Uncaught error or exception | `TaskStatus.failed` | Caught by the dispatcher and reported via `TaskException` |

### `CallbackTask.create` Parameters & Chaining

* **`callback`** *(required)*: Top-level or static `CallbackTaskFunction` (`Future<TaskStatusUpdate?> Function(LogicalTaskContext)`) marked `@pragma('vm:entry-point')`.
* **`earliestStartTime`**: Optional `DateTime` deferred via `TaskOptions.earliestStartTime` (overrides `options?.earliestStartTime` if both are supplied).
* **`startAfterTaskIds` & `startAfterRequires`**: Optional list of prerequisite `taskId`s and final `TaskStatus` condition forwarded to `TaskOptions` (`TaskStatus.complete` requires all to succeed, `null` accepts any final outcome across all, and `failed`/`notFound`/`canceled` waits for all to finish and runs if any matched) — see [Chaining & Dependent Tasks (`startAfterTaskIds`)](lifecycle.md#chaining--dependent-tasks-startaftertaskids).
* **`data`**: Optional JSON-encodable `Map<String, dynamic>` passed to the callback; read it inside your callback with `CallbackTask.dataOf(context)` (or on an instance via `callbackTask.data`).
* **Standard `Task` options**: Supports `options`, `metaData`, `displayName`, `group`, `updates`, `requiresWiFi`, `priority`, `notificationConfig`, `url`, `taskId`, `filename`, `directory`, and `baseDirectory`. `allowPause` is `false` because a running Dart callback cannot be paused mid-execution (you can still cancel a scheduled `CallbackTask` via `cancelTaskWithId` or `reset` before `earliestStartTime`).

```dart
final cleanupTask = CallbackTask.create(
  callback: runCleanup,
  data: {'folder': 'exports'},
  startAfterTaskIds: [download1.taskId, download2.taskId],
  startAfterRequires: TaskStatus.complete, // or null for any final status
);
await FileDownloader().enqueue(cleanupTask);
```

> [!IMPORTANT]
> **Platform & background notes:**
> * If your callback calls other Flutter plugins in a background isolate, pass `registerPlugins: true` to `registerCallbackLogicalTaskHandler` (and on iOS, set `BDPlugin.setPluginRegistrantCallback` in `AppDelegate.swift`).
> * See [Scheduled Execution (`earliestStartTime`)](lifecycle.md#scheduled-execution-earlieststarttime) for iOS network-reachability, `resourceTimeout` (default 4 hours), ~30-second background wake-up budget, Android Doze, and Desktop running-app constraints.

---

## 6. Core API Reference & Background Execution

### `LogicalTask`

* `protocol` *(required)*: Non-empty string identifying the registered `LogicalTaskHandler`.
* `protocolData`: JSON-encodable `Map<String, dynamic>` carrying protocol parameters.
* `url` *(optional, defaults to `''`)*: Primary URL if the protocol has one, or empty if URLs come from `protocolData`.
* Supports all standard `Task` configuration fields (`filename`, `directory`, `baseDirectory`, `headers`, `group`, `updates`, `requiresWiFi`, `retries`, `metaData`, `displayName`, `allowPause`, `priority`, `options`, `transferHints`, `notificationConfig`, `stallTimeout`).
* Nested `LogicalTask` sub-tasks are not supported.

### `LogicalTaskHandler` Lifecycle Methods

| Method | When Called | Default Behavior |
| :--- | :--- | :--- |
| `onStart(context)` | When the `LogicalTask` begins executing, immediately after `TaskStatus.running` is emitted (after `TaskStatus.enqueued` and any `earliestStartTime` delay) | *(required override)* |
| `onSubTaskStatusUpdate(context, update)` | When a child sub-task finishes (`complete`, `failed`, `canceled`, `notFound`) or `paused` | *(required override)* |
| `onSubTaskResumeData(context, resumeData)` | When a child sub-task emits `ResumeData` | Returns empty `LogicalTaskResponse` |
| `onPause(context)` | When the caller pauses the parent `LogicalTask` | Pauses all active sub-tasks & sets parent status `TaskStatus.paused` |
| `onResume(context)` | When the caller resumes a paused `LogicalTask` | Resumes paused sub-tasks & sets parent status `TaskStatus.running` |
| `onCancel(context)` | When the caller cancels the `LogicalTask` or its group is reset | Cancels all active sub-tasks & sets parent status `TaskStatus.canceled` |

### `LogicalTaskContext`

* **`state`**: Mutable JSON-serializable `Map<String, dynamic>` loaded before each callback and persisted automatically by the platform when the handler returns (until the task reaches a final state).
* **`workingDirectory` & `workingDirectoryRelativePath`**: A dedicated per-task scratch directory under `BaseDirectory.applicationSupport`, created automatically before invoking the handler and deleted automatically once the parent task completes, fails, or is canceled.
  * When creating temporary sub-tasks, prefer `baseDirectory: BaseDirectory.applicationSupport` and `directory: context.workingDirectoryRelativePath` so paths stay valid even if iOS relocates the app container between launches.
* **`filePath(Task task, {String? withFilename})`** and **`baseDirectoryPath(BaseDirectory)`**: Resolve paths using fresh platform directories injected into the context for the current invocation—safe to call inside a headless isolate without `path_provider`.
* **`activeSubTaskIds`**: Read-only list of currently active child sub-task IDs tracked by the platform.

### `LogicalTaskResponse` & `LogicalSubTaskRequest`

Each handler callback returns a `LogicalTaskResponse` describing the next actions:
* `tasksToEnqueue`: List of `LogicalSubTaskRequest(task, progressWeight: ..., delay: ..., resumeData: ...)` to start.
* `taskIdsToPause` / `taskIdsToResume` / `taskIdsToCancel`: Pause, resume, or cancel specific sub-tasks.
* `pauseAllSubTasks` / `resumeAllSubTasks` / `cancelAllSubTasks`: Bulk sub-task controls.
* `status` / `statusUpdate`: Update parent status (`statusUpdate` carries exception, HTTP response code, headers, or body).
* `progress`, `expectedFileSize`, `networkSpeed`, `timeRemaining`, `canResume`: Explicit progress/metadata updates for the parent task.
* `LogicalTaskResponse.complete(task, ...)`: Convenience constructor that completes the parent task with `TaskStatus.complete` (and optional `responseBody`, `responseHeaders`, `responseStatusCode`, etc.).
* `LogicalTaskResponse.fail(task, exception)`: Convenience constructor that sets `cancelAllSubTasks: true` and fails the parent task with `exception`.

### Weighted Progress, Native Retries, and Error Handling

* **Weighted progress aggregation**: When `LogicalSubTaskRequest.progressWeight` is supplied, the native/desktop engine computes the parent task's progress in-process (`baseProgress + sum(weight_i * progress_i)`) and updates system notifications smoothly without waking Dart for every progress tick. Returning an explicit `progress` value in `LogicalTaskResponse` sets the new `baseProgress`.
* **Native sub-task auto-retries**: If a child sub-task has `retries > 0` and fails, the native/desktop engine retries it automatically with exponential backoff; `onSubTaskStatusUpdate` is only invoked once retries are exhausted (or when a sub-task completes, pauses, or is canceled).
* **Handler exception safety**: Any uncaught exception thrown inside a `LogicalTaskHandler` is caught by the dispatcher, active sub-tasks are canceled, and the parent task fails cleanly with a `TaskException` so it never hangs.

### Background & Killed-App Execution

When a sub-task finishes on iOS or Android while your app is killed or suspended, the native layer wakes up, launches a headless background Dart isolate if needed, invokes your registered `LogicalTaskHandlerFactory`, executes any returned commands, and updates notifications and persisted state.

To make background execution reliable:
1. **Mark factories with `@pragma('vm:entry-point')`**: Every `LogicalTaskHandlerFactory` passed to `registerLogicalTaskHandler` must be a top-level or static function annotated with `@pragma('vm:entry-point')` so AOT tree-shaking preserves it in release builds.
2. **Keep handlers self-contained**: Do not depend on UI state or main-isolate singletons. Store all cross-step state in `context.state`, and resolve directories with `context.workingDirectory` / `context.filePath`.
3. **Opt-in plugin registration (`registerPlugins`)**: By default (`registerPlugins: false`), the headless background engine only registers `background_downloader` for faster wake-up and lower memory usage. If your handler calls other Flutter plugins (e.g. `flutter_secure_storage`), pass `registerPlugins: true` to `registerLogicalTaskHandler`, `registerHlsLogicalTaskHandler`, `registerDashLogicalTaskHandler`, `registerCallbackLogicalTaskHandler`, `registerTusLogicalTaskHandler`, `registerS3LogicalTaskHandler`, or `registerGcsLogicalTaskHandler`.
4. **iOS `AppDelegate.swift` setup**: Forward `application(_:handleEventsForBackgroundURLSession:completionHandler:)` to `BDPlugin.handleEventsForBackgroundURLSession(identifier:completionHandler:)`. If you use `registerPlugins: true`, also register `BDPlugin.setPluginRegistrantCallback` (see [Lifecycle & Native Callbacks](lifecycle.md#authentication-and-pre--and-post-execution-callbacks)):
   ```swift
   BDPlugin.setPluginRegistrantCallback { registry in
       GeneratedPluginRegistrant.register(with: registry)
   }
   ```
5. **Respect background execution time budgets**: Individual handler callbacks run synchronously in background wake-ups (iOS imposes ~30 seconds per wake-up), so keep Dart work concise (parsing playlists, inspecting files, concatenating segments) and delegate all network I/O to child `Task`s.
6. **Platform availability**: Supported on **iOS**, **Android**, **macOS**, **Windows**, and **Linux**. On desktop platforms, tasks run while the application process is active.
7. **Android foreground & UIDT sub-tasks**: When a `LogicalTask` has a `running` notification configured (along with `priority: 0` / `TransferHint.userInitiated` for UIDT, or `Config.runInForeground`), its download and upload sub-tasks inherit the parent's notification configuration so they qualify for Android foreground/UIDT execution while updating the parent's aggregate notification progress. Control `DataTask` sub-tasks do not inherit the notification configuration.
