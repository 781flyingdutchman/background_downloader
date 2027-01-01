package com.bbflight.background_downloader

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.storage.StorageManager
import android.util.Log
import androidx.core.net.toFile
import androidx.documentfile.provider.DocumentFile
import androidx.preference.PreferenceManager
import com.bbflight.background_downloader.UriUtils.unpack
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.BufferedInputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import android.system.Os
import android.system.ErrnoException
import kotlin.math.absoluteValue
import kotlin.random.Random

class DownloadTaskRunner(context: TaskJobContext) : TaskRunner(context) {

    private var eTagHeader: String? = null
    private var serverAcceptsRanges = false // if true, send resume data on fail
    private var tempFilePath = ""
    private var requiredStartByte = 0L // required start byte within the task range
    private var taskRangeStartByte = 0L // Start of the Task's download range
    private var eTag: String? = null

    private fun shouldSkipExistingFile(): Boolean {
        val skipThreshold = prefs.getInt(BDPlugin.keyConfigSkipExistingFiles, -1)
        if (skipThreshold != -1 && task.filename != "?") {
            val filePath = task.filePath(context.appContext)
            val file = File(filePath)
            if (file.exists()) {
                val fileSize = file.length()
                if (skipThreshold == 0 || fileSize > skipThreshold * 1024L * 1024L) {
                    return true
                }
            }
        }
        return false
    }

    /**
     * Make the request to the [connection] and process the [Task]
     *
     * Returns the [TaskStatus]
     * */
    override suspend fun connectAndProcess(connection: HttpURLConnection): TaskStatus {
        if (!isResume && shouldSkipExistingFile()) {
            responseStatusCode = 304
            return TaskStatus.complete
        }
        if (isResume) {
            val taskRangeHeader = task.headers["Range"] ?: ""
            val taskRange = parseRange(taskRangeHeader)
            taskRangeStartByte = taskRange.first
            val resumeRange = Pair(taskRangeStartByte + requiredStartByte, taskRange.second)
            val newRangeString = "bytes=${resumeRange.first}-${resumeRange.second ?: ""}"
            connection.setRequestProperty("Range", newRangeString)
        }
        val result = super.connectAndProcess(connection)
        if (result == TaskStatus.canceled) {
            deleteTempFile()
        }
        if (result == TaskStatus.failed) {
            prepResumeAfterFailure()
        }
        return result
    }

    /** Process the response to the GET or POST request on this [connection]
     *
     * Returns the [TaskStatus]
     */
    override suspend fun process(
        connection: HttpURLConnection,
    ): TaskStatus {
        if (!isResume && shouldSkipExistingFile()) {
            responseStatusCode = 304
            return TaskStatus.complete
        }

        responseStatusCode = connection.responseCode
        if (connection.responseCode in 200..206) {
            // determine if we are using Uri or not.  Uri means pause/resume not allowed
            val directoryUri = UriUtils.uriFromStringValue(task.directory)
            val usesUri = directoryUri != null
            eTagHeader = connection.headerFields["ETag"]?.first()
            val acceptRangesHeader = connection.headerFields["Accept-Ranges"]
            serverAcceptsRanges =
                acceptRangesHeader?.first() == "bytes" || connection.responseCode == 206
            if (task.allowPause) {
                taskCanResume = !usesUri && serverAcceptsRanges
                processCanResume(
                    task,
                    taskCanResume
                )
            }
            isResume = isResume && connection.responseCode == 206  // confirm resume response
            if (isResume && !prepareResume(connection)) {
                deleteTempFile()
                return TaskStatus.failed
            }
            val weakETagRefused = eTag?.startsWith("W/") == true &&
                    prefs.getInt(BDPlugin.keyConfigAllowResumeOnWeakEtag, -1) != 0
            if (isResume && (eTagHeader != eTag || weakETagRefused)) {
                deleteTempFile()
                Log.i(TAG, "Cannot resume: ETag is not identical, or is weak")
                taskException = TaskException(
                    ExceptionType.resume,
                    description = "Cannot resume: ETag is not identical, or is weak"
                )
                return TaskStatus.failed
            }
            // Determine destination - either [destFilePath] or [destUri]
            // If no filename is set, get from headers or url, and update the task
            var destFilePath = if (usesUri) "" else task.filePath(context.appContext)
            var (uriFilename, destUri) = if (task.isUriTask()) unpack(task.filename) else Pair(task.filename, null)
            if (!task.hasFilename()) {
                // If no filename is set, get from headers or url, and update the task
                if (usesUri) {
                    uriFilename = suggestFilename(connection.headerFields, task.url)
                    if (uriFilename.isEmpty()) {
                        uriFilename = "${Random.nextInt().absoluteValue}"
                    }
                    task = task.copyWith(
                        filename = if (destUri == null) uriFilename else UriUtils.pack(
                            uriFilename,
                            destUri
                        )
                    )
                } else {
                    destFilePath = destFilePath(connection)
                }
            }
            extractResponseHeaders(connection.headerFields)
            extractContentType(connection.headerFields)
            val contentLength = getContentLength(connection.headerFields, task)
            // determine tempFile, or set to null if Uri is used
            val tempFile = if (!usesUri) {
                val applicationSupportPath =
                    baseDirPath(context.appContext, BaseDirectory.applicationSupport)
                val cachePath = baseDirPath(context.appContext, BaseDirectory.temporary)
                if (applicationSupportPath == null || cachePath == null) {
                    throw IllegalStateException("External storage is requested but not available")
                }
                val sharedPrefs = PreferenceManager.getDefaultSharedPreferences(context.appContext)
                val tempFilePathConfig = sharedPrefs.getString(BDPlugin.keyConfigTempFilePath, null)
                val tempDir = if (!tempFilePathConfig.isNullOrEmpty()) {
                    File(tempFilePathConfig)
                } else {
                    when (sharedPrefs.getInt(BDPlugin.keyConfigUseCacheDir, -2)) {
                        0 -> File(cachePath) // 'always'
                        -1 -> File(applicationSupportPath) // 'never'
                        else -> {
                            // 'whenAble' -> determine based on cache quota
                            val storageManager =
                                context.appContext.getSystemService(Context.STORAGE_SERVICE) as StorageManager
                            val cacheQuota = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                storageManager.getCacheQuotaBytes(
                                    storageManager.getUuidForPath(
                                        File(cachePath)
                                    )
                                )
                            } else {
                                50L shl (20)  // for older OS versions, assume 50MB
                            }
                            if (contentLength < cacheQuota / 2) File(cachePath) else File(
                                applicationSupportPath
                            )
                        }
                    }
                }
                if (!tempDir.exists()) {
                    tempDir.mkdirs()
                }
                tempFilePath =
                    tempFilePath.ifEmpty { "${tempDir.absolutePath}/com.bbflight.background_downloader${Random.nextInt()}" }

                // confirm enough storage space for download
                if (insufficientSpace(context.appContext, contentLength)) {
                    Log.i(
                        TAG,
                        "Insufficient space to store the file to be downloaded for taskId ${task.taskId}"
                    )
                    taskException = TaskException(
                        ExceptionType.fileSystem,
                        description = "Insufficient space to store the file to be downloaded"
                    )
                    return TaskStatus.failed
                }
                File(tempFilePath)
            } else {
                null
            }
            val outputStream: java.io.OutputStream = if (tempFile != null) {
                FileOutputStream(tempFile, isResume)
            } else {
                // no tempFile, because we have a Uri
                uriFilename = sanitizeFilename(uriFilename ?: "").ifEmpty {
                    "${java.security.SecureRandom().nextInt(Int.MAX_VALUE)}"
                }
                if (directoryUri!!.scheme == "file") {
                    // fileUri is converted to a File, then to a FileOutputStream
                    val dirObject = directoryUri.toFile()
                    val destFile = if (destUri == null) {
                        val candidate = File(dirObject, uriFilename)
                        destUri = Uri.fromFile(candidate)
                        // Store destination Uri in task
                        task = task.copyWith(filename = UriUtils.pack(uriFilename, destUri))
                        candidate
                    } else {
                        destUri.toFile()
                    }
                    if (!isFileWithinDirectory(destFile, dirObject)) {
                        val message = "Destination file escapes target directory URI: $destFile"
                        Log.e(TAG, message)
                        taskException = TaskException(
                            ExceptionType.fileSystem,
                            description = message
                        )
                        return TaskStatus.failed
                    }
                    FileOutputStream(destFile)
                } else {
                    // other URL scheme will be attempted to resolve using content resolver
                    val resolver = context.appContext.contentResolver
                    // create destination Uri if not already exists
                    val documentFile = DocumentFile.fromTreeUri(context.appContext, directoryUri)
                    destUri = destUri ?: documentFile?.createFile(task.mimeType, uriFilename)?.uri
                    if (destUri == null) {
                        val message =
                            "Failed to create document within directory with URI: $directoryUri"
                        Log.e(TAG, message)
                        taskException = TaskException(
                            ExceptionType.fileSystem,
                            description = message
                        )
                        return TaskStatus.failed
                    }
                    val newFilename = getFilenameFromUri(destUri)
                    if (newFilename.isNotEmpty()) {
                        uriFilename = newFilename
                    }
                    task = task.copyWith(filename = UriUtils.pack(uriFilename, destUri))
                    val os = resolver.openOutputStream(destUri)
                    if (os == null) {
                        val message = "Failed to open output stream for URI: $destUri"
                        Log.e(TAG, message)
                        taskException = TaskException(
                            ExceptionType.fileSystem,
                            description = message
                        )
                        return TaskStatus.failed
                    } else os
                }
            }
            if (contentLength > 0) {
                BDPlugin.remainingBytesToDownload[task.taskId] = contentLength
            } else {
                BDPlugin.remainingBytesToDownload.remove(task.taskId)
            }
            determineRunInForeground(task, contentLength) // sets 'runInForeground'
            context.updateEstimatedNetworkBytes(contentLength, 0L)
            // transfer the bytes from the server to the output stream
            val transferBytesResult: TaskStatus
            outputStream.use { os ->
                BufferedInputStream(connection.inputStream).use { inputStream ->
                    transferBytesResult = transferBytes(
                        inputStream, os, contentLength, task
                    )
                }
                os.flush()
            }
            // act on the result of the bytes transfer
            when (transferBytesResult) {
                TaskStatus.complete -> {
                    if (tempFile == null) {
                        Log.i(
                            TAG, "Successfully downloaded taskId ${task.taskId} to URI $destUri"
                        )
                    } else {
                        // move file from its temp location to the destination
                        val destFile = File(destFilePath)
                        if (task.baseDirectory != BaseDirectory.root) {
                            val baseDir = baseDirPath(context.appContext, task.baseDirectory)
                                ?: throw IllegalStateException("External storage is requested but not available")
                            if (!isFileWithinDirectory(destFile, File(baseDir))) {
                                deleteTempFile()
                                val message = "Destination path escapes base directory: $destFilePath"
                                Log.e(TAG, message)
                                taskException = TaskException(
                                    ExceptionType.fileSystem,
                                    description = message
                                )
                                return TaskStatus.failed
                            }
                        }
                        val dir = destFile.parentFile!!
                        if (!dir.exists()) {
                            dir.mkdirs()
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            withContext(Dispatchers.IO) {
                                try {
                                    Files.move(
                                        tempFile.toPath(),
                                        destFile.toPath(),
                                        StandardCopyOption.REPLACE_EXISTING,
                                        StandardCopyOption.ATOMIC_MOVE,
                                    )
                                } catch (e: java.nio.file.FileSystemException) {
                                    // Fallback if moving across different filesystems/mount points (EXDEV / Cross-device link)
                                    Log.d(TAG, "Files.move failed ($e), falling back to copy + delete")
                                    Files.copy(
                                        tempFile.toPath(),
                                        destFile.toPath(),
                                        StandardCopyOption.REPLACE_EXISTING,
                                    )
                                    deleteTempFile()
                                }
                            }
                            setFileOwnership(destFile)
                        } else {
                            tempFile.copyTo(destFile, overwrite = true)
                            deleteTempFile()
                            setFileOwnership(destFile)
                        }
                        Log.i(
                            TAG, "Successfully downloaded taskId ${task.taskId} to $destFilePath"
                        )
                    }
                    return TaskStatus.complete
                }

                TaskStatus.canceled -> {
                    cleanup(usesUri, destUri)
                    Log.i(TAG, "Canceled taskId ${task.taskId}")
                    return TaskStatus.canceled
                }

                TaskStatus.paused -> return pauseResult(usesUri, destUri, bytesTotal + startByte)

                TaskStatus.enqueued -> {
                    // Special status, in this context means that the task timed out
                    return timeoutResult(usesUri, destUri, bytesTotal + startByte)
                }

                TaskStatus.failed -> {
                    // resume after failure is prepared in [connectAndProcess]
                    return TaskStatus.failed
                }

                else -> {
                    Log.e(TAG, "Unknown transferBytesResult $transferBytesResult")
                    cleanup(usesUri, destUri)
                    return TaskStatus.failed
                }
            }
        } else {
            // HTTP response code not OK
            Log.i(
                TAG,
                "Response code ${connection.responseCode} for taskId ${task.taskId}"
            )
            val errorContent = responseErrorContent(connection)
            taskException = TaskException(
                ExceptionType.httpResponse, httpResponseCode = connection.responseCode,
                description = if (errorContent?.isNotEmpty() == true) errorContent else connection.responseMessage
            )
            return if (connection.responseCode == 404) {
                responseBody = errorContent
                TaskStatus.notFound
            } else {
                TaskStatus.failed
            }
        }
    }

    /**
     * Returns the final [TaskStatus] for a task that was paused, with [resumeStart]
     * the number of bytes in the temp file.
     *
     * Posts resume data if the task can resume, otherwise fails the task
     */
    private suspend fun pauseResult(usesUri: Boolean, destUri: Uri?, resumeStart: Long): TaskStatus {
        if (taskCanResume) {
            Log.i(TAG, "Task ${task.taskId} paused")
            processResumeData(
                ResumeData(
                    task, tempFilePath, resumeStart, eTagHeader
                ), prefs, context.appContext
            )
            return TaskStatus.paused
        }
        if (TaskCoordinator.isPendingReEnqueue(task) && serverAcceptsRanges) {
            // pause was triggered by re-enqueue request due to WiFi requirement change
            // so we only store local resumeData without posting it
            Log.i(TAG, "Task ${task.taskId} paused in order to re-enqueue")
            TaskCoordinator.putResumeData(
                context.appContext,
                ResumeData(task, tempFilePath, resumeStart, eTagHeader),
                expectedGeneration = context.generation
            )
            return TaskStatus.paused
        }
        Log.i(TAG, "Task ${task.taskId} cannot resume, therefore pause failed")
        taskException = TaskException(
            ExceptionType.resume,
            description = "Task was paused but cannot resume"
        )
        cleanup(usesUri, destUri)
        return TaskStatus.failed
    }

    /**
     * Returns the final [TaskStatus] for a task that timed out, with [resumeStart]
     * the number of bytes in the temp file.
     *
     * If allowed, pauses the task and schedules the resume task immediately,
     * otherwise fails the task. Never returns [TaskStatus.enqueued]
     */
    private suspend fun timeoutResult(usesUri: Boolean, destUri: Uri?, resumeStart: Long): TaskStatus {
        if (!task.allowPause) {
            Log.i(TAG, "Task ${task.taskId} timed out")
            taskException =
                TaskException(
                    ExceptionType.connection,
                    description = "Task timed out"
                )
            return TaskStatus.failed
        }
        if (taskCanResume) {
            Log.i(
                TAG,
                "Task ${task.taskId} paused due to timeout, will resume in 1 second"
            )
            val resumeData = ResumeData(task, tempFilePath, resumeStart, eTagHeader)
            val enqueueItem = EnqueueItem(
                context = context.appContext,
                task = task,
                notificationConfigJsonString = notificationConfigJsonString,
                resumeData = resumeData
            )
            TaskCoordinator.scope.launch {
                enqueueItem.reEnqueue(afterDelayMillis = 1000)
            }
            return TaskStatus.paused
        }
        Log.i(TAG, "Task ${task.taskId} timed out and cannot pause/resume")
        taskException =
            TaskException(ExceptionType.connection, description = "Task timed out")
        cleanup(usesUri, destUri)
        return TaskStatus.failed
    }

    /**
     * Pause interrupted the task outside of [transferBytes], e.g. while waiting
     * for the response. Resume from whatever is in the temp file, if possible
     */
    override suspend fun handlePause(): TaskStatus {
        prepareInterruptedResume()
        return pauseResult(usesUriDestination(), unpack(task.filename).second, tempFileLength())
    }

    /**
     * Timeout interrupted the task outside of [transferBytes], e.g. while
     * waiting for the response. Resume from whatever is in the temp file, if possible
     */
    override suspend fun handleTimeout(): TaskStatus {
        prepareInterruptedResume()
        return timeoutResult(usesUriDestination(), unpack(task.filename).second, tempFileLength())
    }

    /**
     * Prepare state for [handlePause] and [handleTimeout]: resume is only
     * possible if the temp file holds data, and if the task already
     * established that it can resume (in this or in a previous run)
     */
    private fun prepareInterruptedResume() {
        val hasTempData = !usesUriDestination() && tempFileLength() > 0
        taskCanResume = task.allowPause && hasTempData && (taskCanResume || isResume)
        eTagHeader = eTagHeader ?: eTag
    }

    /** True if the destination of this task is a Uri */
    private fun usesUriDestination() = UriUtils.uriFromStringValue(task.directory) != null

    /** Length of the temp file, or 0 if it does not exist */
    private fun tempFileLength(): Long {
        if (tempFilePath.isEmpty()) return 0
        val tempFile = File(tempFilePath)
        return if (tempFile.exists()) tempFile.length() else 0
    }

    /**
     * Return destination filePath where the filename is set based on response headers, and
     * update the [task] accordingly
     */
    private fun destFilePath(connection: HttpURLConnection): String {
        val destFilePath = task.filePath(context.appContext)
        task = task.withSuggestedFilenameFromResponseHeaders(
            context.appContext,
            connection.headerFields,
            unique = true
        )
        val dirName = File(destFilePath).parent ?: ""
        return if (dirName.isEmpty()) task.filename else "$dirName/${task.filename}"
    }


    /**
     * Return true if this is a resume, and resume is possible,
     * given [tempFilePath] and [requiredStartByte]
     * */
    override fun determineIfResume(): Boolean {
        // set tempFilePath from resume data, or "" if a new tempFile is needed
        requiredStartByte = context.getInputLong(keyStartByte, 0)
        if (requiredStartByte == 0L) {
            return false
        }
        eTag = context.getInputString(keyETag)
        tempFilePath = if (requiredStartByte > 0) context.getInputString(keyResumeDataData) ?: ""
        else ""
        val tempFile = File(tempFilePath)
        if (tempFile.exists()) {
            val tempFileLength = tempFile.length()
            if (tempFileLength == requiredStartByte) {
                return true
            } else {
                // attempt to truncate the file to the expected size
                Log.d(
                    TAG,
                    "File length = ${tempFile.length()} vs requiredStartByte = $requiredStartByte"
                )
                if (tempFileLength > requiredStartByte && Build.VERSION.SDK_INT >= 26) {
                    try {
                        val fileChannel =
                            FileChannel.open(tempFile.toPath(), StandardOpenOption.WRITE)
                        fileChannel.truncate(requiredStartByte)
                        fileChannel.close()
                        Log.d(TAG, "Truncated temp file to desired length")
                        return true
                    } catch (e: IOException) {
                        e.printStackTrace()
                    }
                }
                Log.i(TAG, "Partially downloaded file is corrupted, resume not possible")
            }
        } else {
            Log.i(TAG, "Partially downloaded file not available, resume not possible")
        }
        return false
    }

    /** Prepare for resume if possible
     *
     * Returns true if task can continue, false if task failed.
     * Extracts and parses Range headers, and truncates temp file
     */
    private fun prepareResume(connection: HttpURLConnection): Boolean {
        if (tempFilePath.isEmpty()) {
            return false
        }
        val contentRanges = connection.headerFields["Content-Range"]
        if (contentRanges == null || contentRanges.size > 1) {
            Log.i(
                TAG, "Could not " +
                        "process partial response Content-Range"
            )
            return false
        }
        val range = contentRanges.first()
        val contentRangeRegEx = Regex("(\\d+)-(\\d+)/(\\d+)")
        val matchResult = contentRangeRegEx.find(range)
        if (matchResult == null) {
            Log.i(TAG, "Could not process partial response Content-Range $range")
            taskException = TaskException(
                ExceptionType.resume,
                description = "Could not process partial response Content-Range $range"
            )
            return false
        }
        val start = matchResult.groups[1]?.value?.toLong()!!
        val tempFile = File(tempFilePath)
        val tempFileLength = tempFile.length()
        startByte = start - taskRangeStartByte // relative to start of range
        if (startByte > tempFileLength) {
            Log.i(TAG, "Offered range not feasible: $range with startByte $startByte")
            taskException = TaskException(
                ExceptionType.resume,
                description = "Offered range not feasible: $range with startByte $startByte"
            )
            return false
        }
        // resume possible, set start conditions
        try {
            RandomAccessFile(tempFilePath, "rw").use { it.setLength(startByte) }
        } catch (_: IOException) {
            Log.i(TAG, "Could not truncate temp file")
            taskException =
                TaskException(
                    ExceptionType.resume,
                    description = "Could not truncate temp file"
                )
            return false
        }
        return true
    }

    /**
     * Attempt to allow resume after failure by sending resume data
     * back to Dart
     *
     * If this is not possible, the temp file will be deleted
     */
    private suspend fun prepResumeAfterFailure() {
        // a Uri download has no temp file, and the temp file may have been deleted already
        val tempFile = if (tempFilePath.isNotEmpty()) File(tempFilePath) else null
        val hasTempFile = tempFile != null && tempFile.exists()
        val verifiedBytes = if (tempFile != null && hasTempFile) {
            kotlin.math.min(bytesTotal + startByte, tempFile.length())
        } else {
            0L
        }
        val retryConfig = task.options?.retryConfig
        val minResumeBytes = if (retryConfig?.resetRetriesOnProgress == true) {
            kotlin.math.min(1L shl 20, retryConfig.minProgressBytes)
        } else {
            1L shl 20
        }
        if (hasTempFile && serverAcceptsRanges && (verifiedBytes > minResumeBytes || (isResume && verifiedBytes > 0L))) {
            val resumeData = ResumeData(
                task, tempFilePath, verifiedBytes, eTagHeader
            )
            if (RetryPolicy.willRetryAfterFailure(
                    TaskStoreProvider.getInstance(context.appContext),
                    task,
                    verifiedBytes
                )
            ) {
                // Keep resume data internally for the upcoming native retry rather than posting to Dart
                pendingRetryResumeData = resumeData
            } else {
                processResumeData(resumeData, prefs, context.appContext)
            }
        } else {
            // if it cannot be resumed, delete the temp file
            deleteTempFile()
        }
    }

    /**
     * Deletes the temp file associated with this download
     */
    private fun deleteTempFile() {
        if (tempFilePath.isNotEmpty()) {
            try {
                val tempFile = File(tempFilePath)
                tempFile.delete()
            } catch (_: IOException) {
                Log.i(TAG, "Could not delete temp file at $tempFilePath")
            }
        }
    }

    /**
     * Deletes the destination Uri at [uri]
     */
    private fun deleteDestinationUri(uri: Uri) {
        try {
            context.appContext.contentResolver.delete(uri, null, null)
        } catch (_: Exception) {
            Log.i(TAG, "Could not delete file at $uri")
        }
    }

    /**
     * Cleanup by deleting the temp file or destination uri
     */
    private fun cleanup(usesUri: Boolean, destUri: Uri?) {
        if (usesUri && destUri != null) {
            deleteDestinationUri(destUri)
        } else {
            deleteTempFile()
        }
    }

    /**
     * Aligns the group ownership of [destFile] with its parent directory.
     *
     * Moving a temp file out of Android's cache directory via `Files.move` preserves the
     * cache GID, causing Android to keep counting the file as cache. Matching the parent
     * directory's GID unmarks files moved to non-cache directories while preserving
     * the cache GID when the destination is intentionally in cache (`BaseDirectory.temporary`).
     */
    private fun setFileOwnership(destFile: File) {
        val parentDir = destFile.absoluteFile.parentFile ?: return
        val finalPath = destFile.absolutePath
        try {
            val parentGid = Os.stat(parentDir.absolutePath).st_gid
            val fileGid = Os.stat(finalPath).st_gid
            if (fileGid != parentGid) {
                Os.chown(finalPath, -1, parentGid)
            }
        } catch (e: ErrnoException) {
            // Log the error, common if the filesystem doesn't support chown or due to permissions.
            // Check OsConstants for specific errno values if needed.
            Log.w(
                TAG,
                "Failed to change group ownership for $finalPath: ${e.message}"
            )
        }
    }

}
