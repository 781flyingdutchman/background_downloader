# Topic Index

Use this index to find documentation for specific topics and keywords.

## A
*   **Absolute path**: [File Storage & Locations](storage.md#specifying-the-location-of-the-file) - why to avoid them on mobile
*   **allowResumeOnWeakEtag**: [Configuration](CONFIG.md#android-desktop-resuming-with-a-weak-etag) - resuming downloads from servers that send weak ETags
*   **Active transfers**: [Transfers](transfers.md#5-transfer-collections--queries) - querying active transfers
*   **Architecture**: [Architecture](../ARCHITECTURE.md) - native SQLite `TaskStore`, `TaskCoordinator`, and module overview
*   **Authentication**: [Callbacks & Auth](lifecycle.md#authentication-and-pre--and-post-execution-callbacks) - managing tokens and auth headers
*   **AWS S3 Multipart**: [Logical Tasks (S3)](logical_tasks.md#42-aws-s3--s3-compatible-multipart-uploads) - opt-in S3 & S3-compatible multipart uploads

## B
*   **Background execution**: [README](../README.md#a-background-file-downloader-and-uploader-for-ios-android-macos-windows-and-linux) - general introduction
*   **BaseDirectory**: [File Storage & Locations](storage.md#specifying-the-location-of-the-file) - choosing where to store files
*   **Batch**: [Transfers](transfers.md#batch-transfers-transfersstartall) - starting batch transfers with `transfers.startAll` (or `enqueueAll` in [Database & Monitoring](database.md))
*   **Binary upload**: [Uploads](uploads.md#2-binary-uploads-transferhintbinaryupload) - raw binary body upload (`TransferHint.binaryUpload`)
*   **Bypassing permissions**: [Permissions](permissions.md#bypassing-permissions-on-ios) - for iOS compile time

## C
*   **Cache directory**: [Configuration](CONFIG.md#android-when-to-use-the-cache-directory) - correct usage on Android
*   **Cancel**: [Transfers](transfers.md#action-methods) and [Lifecycle](lifecycle.md#canceling-pausing-and-resuming-tasks) - canceling transfers and tasks
*   **Callbacks**: [Database & Monitoring](database.md#option-2-using-callbacks) - using callbacks for status updates
*   **CallbackTask**: [Logical Tasks (CallbackTask)](logical_tasks.md#5-scheduled--background-dart-callbacks-callbacktask) - running scheduled or background Dart callbacks via `LogicalTask`
*   **Chaining tasks (`startAfterTaskIds`)**: [Lifecycle](lifecycle.md#chaining--dependent-tasks-startaftertaskids) - running tasks only after prerequisite tasks reach a final `TaskStatus`
*   **Central monitoring**: [Database & Monitoring](database.md) - monitoring all tasks in one place
*   **Cleanup**: [Database & Monitoring](database.md#automated-database-cleanup) - managing database size
*   **Configuration**: [Configuration](CONFIG.md) - global settings
*   **Content-Disposition**: [Downloads](downloads.md#5-server-suggested-filenames) - using server suggested filenames
*   **Content URI**: [URIs](URI.md#android-1) - working with Android content providers
*   **Cookies**: [Requests](requests.md#cookies) - handling session cookies

## D
*   **DASH / MPEG-DASH (`.mpd`)**: [Logical Tasks (HLS & DASH)](logical_tasks.md#32-mpeg-dash-mpd-streams) - downloading `.mpd` manifests and segments
*   **DashDownloadTask**: [Logical Tasks (HLS & DASH)](logical_tasks.md#32-mpeg-dash-mpd-streams) - creating a DASH download task
*   **Database**: [Database & Monitoring](database.md) - persistent task tracking
*   **DataTask**: [Requests](requests.md#datatask-scheduled-execution) - background server requests (no file)
*   **Debug**: [Configuration](CONFIG.md#android-desktop-bypassing-https-tls-certificate-validation) - bypassing TLS for local testing
*   **Dependent tasks (`startAfterTaskIds`)**: [Lifecycle](lifecycle.md#chaining--dependent-tasks-startaftertaskids) - multi-task fan-in, failure handlers, and post-transfer cleanup via `TaskOptions.startAfterTaskIds` and `startAfterRequires`
*   **Directory**: [File Storage & Locations](storage.md) - specifying subdirectories
*   **DownloadTask**: [Downloads](downloads.md#downloadtask) - creating a download task

## E
*   **earliestStartTime**: [Lifecycle](lifecycle.md#scheduled-execution-earlieststarttime) - scheduling tasks to start at or after a specific date/time
*   **Enqueue**: [Database & Monitoring](database.md) - starting background tasks
*   **External storage**: [Configuration](CONFIG.md#android-external-storage) - using SD cards on Android

## F
*   **Filename**: [File Storage & Locations](storage.md) - naming your files
*   **File Picker**: [URIs](URI.md#key-concepts) - letting users choose files
*   **Foreground service**: [Configuration](CONFIG.md#android-run-task-in-foreground) - long running tasks on Android
*   **Form fields**: [Uploads](uploads.md#3-multipart-form-uploads) - uploading data with files

## G
*   **GCS Resumable Upload**: [Logical Tasks (GCS)](logical_tasks.md#43-google-cloud-storage-resumable-uploads) - opt-in Google Cloud Storage resumable uploads (`308 Resume Incomplete`)
*   **GcsUploadTask**: [Logical Tasks (GCS)](logical_tasks.md#43-google-cloud-storage-resumable-uploads) - creating a GCS resumable upload task
*   **getOrStart / getOrStartAll**: [Transfers](transfers.md#resume--reconnection-transfersgetorstart-and-getorstartall) - finding or starting transfers
*   **Group**: [Lifecycle](lifecycle.md#grouping-tasks) - managing bunches of tasks together

## H
*   **Headers**: [Parameters](parameters.md#headers) - adding HTTP headers
*   **HLS (`.m3u8`)**: [Logical Tasks & HLS](logical_tasks.md#31-hls-m3u8-streams) - downloading `.m3u8` playlists and segments
*   **Holding Queue**: [Lifecycle](lifecycle.md#holding-queue) - limiting concurrency natively (recommended)

## I
*   **iOS**: [README](../README.md#ios) - setup and info

## L
*   **Listeners**: [Database & Monitoring](database.md#option-1-using-an-event-listener) - streaming status updates
*   **Localization**: [Configuration](CONFIG.md#ios-localization) - translating notification buttons
*   **LogicalTask**: [Logical Tasks (HLS & DASH)](logical_tasks.md) - pure-Dart multi-step protocol extensions
*   **LogicalTaskHandler**: [Logical Tasks](logical_tasks.md#2-implementing-a-custom-logicaltask-protocol) - implementing custom protocol handlers

## M
*   **M3U8**: [Logical Tasks (HLS & DASH)](logical_tasks.md#31-hls-m3u8-streams) - opt-in HLS playlist downloading
*   **MPD / MPEG-DASH**: [Logical Tasks (HLS & DASH)](logical_tasks.md#32-mpeg-dash-mpd-streams) - opt-in DASH manifest downloading
*   **Metadata**: [Parameters](parameters.md#metadata-and-displayname) - storing user data with tasks
*   **Mime type**: [Parameters](parameters.md#mimetype) - specifying file types
*   **Monitoring**: [Database & Monitoring](database.md) - tracking progress and status
*   **mTLS**: [Configuration](CONFIG.md#desktop-mutual-tls-mtls-client-certificate-authentication) - mutual TLS client certificate authentication
*   **Multi-part upload**: [Uploads](uploads.md#4-uploading-multiple-files-multiuploadtask) - uploading multiple files

## N
*   **Notifications**: [Notifications](notifications.md) - showing status to users

## O
*   **Offline resilience**: [Transfers](transfers.md#9-network-aware-offline-resilience--stall-watchdog) - automatic holding and retry on reconnect
*   **Open file**: [Notifications](notifications.md#opening-a-downloaded-file) - opening files on tap

## P
*   **Parallel downloads**: [Downloads](downloads.md#4-parallel-downloads) - chunked downloads
*   **Parameters**: [Parameters](parameters.md) - optional task settings
*   **Pause**: [Transfers](transfers.md#action-methods) and [Lifecycle](lifecycle.md#canceling-pausing-and-resuming-tasks) - pausing downloads
*   **Permissions**: [Permissions](permissions.md) - handling user permissions
*   **Pickers**: [URIs](URI.md) - file and directory pickers
*   **Post**: [Parameters](parameters.md#post) - sending data with requests
*   **Priority**: [Parameters](parameters.md#priority) - task priority and UIDT
*   **Progress updates**: [Status & Progress Updates](status_updates.md) - how task status and progress is communicated
*   **Protocol extensions**: [Logical Tasks](logical_tasks.md#2-implementing-a-custom-logicaltask-protocol) - custom Dart protocols with `LogicalTask`
*   **Proxy**: [Configuration](CONFIG.md#http-proxy) - setting a network proxy

## Q
*   **Queue**: [Lifecycle](lifecycle.md#managing-tasks-and-the-queue) - managing the task queue

## R
*   **Request**: [Requests](requests.md#request-immediate-execution) - simple HTTP requests
*   **Resume**: [Transfers](transfers.md#action-methods) and [Lifecycle](lifecycle.md#canceling-pausing-and-resuming-tasks) - resuming downloads
*   **Retries**: [Parameters](parameters.md#retries) - automatic retries
*   **RetryConfig**: [Parameters](parameters.md#retries) - progress-aware retries and configurable backoff (`TaskOptions.retryConfig`)

## S
*   **S3 Multipart (`S3MultipartUploadTask`)**: [Logical Tasks (S3)](logical_tasks.md#42-aws-s3--s3-compatible-multipart-uploads) - opt-in AWS S3 & S3-compatible multipart uploads
*   **Scoping / FileDownloader.scoped**: [Transfers](transfers.md#7-scoping-with-filedownloaderscoped) - isolated namespaces for packages and modules
*   **Scheduled execution (`earliestStartTime`)**: [Lifecycle](lifecycle.md#scheduled-execution-earlieststarttime) and [CallbackTask](logical_tasks.md#5-scheduled--background-dart-callbacks-callbacktask) - deferring task execution until a specific date/time
*   **`startAfterTaskIds` / `startAfterRequires`**: [Lifecycle](lifecycle.md#chaining--dependent-tasks-startaftertaskids) - delaying task start until prerequisite tasks finish
*   **Shared storage**: [File Storage & Locations](storage.md#shared-and-scoped-storage) - Photos, Downloads, etc.
*   **Server suggested filename**: [Downloads](downloads.md#5-server-suggested-filenames) - using names from headers
*   **Stall timeout**: [Transfers](transfers.md#9-network-aware-offline-resilience--stall-watchdog) - watchdog timeout for inactive transfers
*   **Start**: [Database & Monitoring](database.md#getting-started) - initializing the downloader
*   **transfers.start**: [Transfers](transfers.md#single-transfer-transfersstart) - starting a managed transfer
*   **transfers.startAll**: [Transfers](transfers.md#batch-transfers-transfersstartall) - starting batch transfers
*   **Status updates**: [Status & Progress Updates](status_updates.md) - how task status and progress is communicated
*   **Storage**: [File Storage & Locations](storage.md) - where files go

## T
*   **Task**: [Downloads](downloads.md) - base object for all operations
*   **Task dependencies**: [Lifecycle](lifecycle.md#chaining--dependent-tasks-startaftertaskids) - chaining tasks and fan-in dependencies with `TaskOptions.startAfterTaskIds`
*   **tempFilePath**: [Configuration](CONFIG.md#android-desktop-custom-temporary-directory-path) - configuring custom temporary directory path
*   **Temporary directory**: [Configuration](CONFIG.md#android-desktop-custom-temporary-directory-path) and [File Storage](storage.md#the-basedirectory-enum) - managing temp storage
*   **Timeout**: [Configuration](CONFIG.md#timeouts) - setting timeouts
*   **Tracking**: [Database & Monitoring](database.md) - tracking tasks
*   **Transfer**: [Transfers](transfers.md) - first-class transfer handle and API
*   **TransferButton**: [Transfers](transfers.md#transferbutton) - reactive UI action button
*   **TransferHint**: [Transfers](transfers.md#6-smart-tuning-with-transferhint--android-14-uidt) - composable task tuning hints
*   **TransferListTile**: [Transfers](transfers.md#transferlisttile) - reactive UI list tile widget
*   **TransferProgressBar**: [Transfers](transfers.md#transferprogressbar) - reactive UI progress bar widget
*   **TLS**: [Configuration](CONFIG.md#android-desktop-bypassing-https-tls-certificate-validation) - certificate validation
*   **TUS (`TusUploadTask`)**: [Logical Tasks (TUS)](logical_tasks.md#41-tus-100-resumable-uploads) - opt-in TUS (`1.0.0`) resumable uploads

## U
*   **UIDT**: [Parameters](parameters.md#priority) - User Initiated Data Transfer (Android 14+)
*   **unreliableNetwork**: [Parameters](parameters.md#transferhints) / [Transfers](transfers.md#6-smart-tuning-with-transferhint--android-14-uidt) - preset hint for flaky connections (`RetryConfig.unreliableNetwork`)
*   **Updates**: [Status & Progress Updates](status_updates.md) - how task status and progress is communicated
*   **UploadTask**: [Uploads](uploads.md) - creating an upload task
*   **URI**: [URIs](URI.md) - working with URIs instead of files

## W
*   **WiFi**: [Parameters](parameters.md#requireswifi) - restricting to WiFi
