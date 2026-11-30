package com.bbflight.background_downloader

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.util.Log
import androidx.core.content.FileProvider
import androidx.core.content.FileProvider.getUriForFile
import java.io.File


class OpenFileProvider : FileProvider(R.xml.bgd_file_paths)

private val protectedInternalDirs = setOf(
    "shared_prefs",
    "databases",
    "code_cache",
    "no_backup"
)

/**
 * Returns `true` if [canonicalPath] points inside sensitive internal app or plugin metadata
 * directories (`shared_prefs`, `databases`, `code_cache`, `no_backup`, or `backgroundDownloader*`
 * Localstore collections) that must never be shared via `FLAG_GRANT_READ_URI_PERMISSION`.
 */
internal fun isProtectedInternalPath(canonicalPath: String, dataDirCanonicalPath: String): Boolean {
    val normalizedPath = canonicalPath.replace('\\', '/')
    val normalizedDataDir = dataDirCanonicalPath.replace('\\', '/').trimEnd('/')
    val segments = normalizedPath.split('/').filter { it.isNotEmpty() }
    if (segments.any { it.startsWith("backgroundDownloader") }) {
        return true
    }
    if (normalizedPath.startsWith("$normalizedDataDir/")) {
        val relative = normalizedPath.removePrefix("$normalizedDataDir/")
        val topDir = relative.substringBefore('/')
        if (protectedInternalDirs.contains(topDir)) {
            return true
        }
    }
    return false
}

/**
 * Returns `true` if an `OpenFileProvider` URI targets protected internal metadata directories.
 */
internal fun isProtectedProviderUriPath(uriPath: String?): Boolean {
    if (uriPath.isNullOrEmpty()) return true
    val segments = uriPath.replace('\\', '/').split('/').filter { it.isNotEmpty() }
    if (segments.contains("..")) return true
    return segments.any {
        protectedInternalDirs.contains(it) || it.startsWith("backgroundDownloader")
    }
}

/**
 * Opens the file at the given path or URI in the default file manager app.
 */
fun doOpenFile(
    activity: Activity,
    filePathOrUriString: String,
    mimeType: String,
    task: Task? = null
): Boolean {
    val uri = Uri.parse(filePathOrUriString)
    val providerAuthority = activity.packageName + ".com.bbflight.background_downloader.fileprovider"
    val dataDirCanonical = try {
        File(activity.applicationInfo.dataDir).canonicalPath
    } catch (_: Exception) {
        activity.applicationInfo.dataDir
    }
    val intent = Intent(Intent.ACTION_VIEW)
    try {
        val contentUri = when (uri.scheme) {
            "content" -> {
                if (uri.authority == providerAuthority && isProtectedProviderUriPath(uri.path)) {
                    Log.w(BDPlugin.TAG, "Refusing to open protected OpenFileProvider URI: $uri")
                    return false
                }
                uri
            }

            "file", null -> {
                val targetFile = if (uri.scheme == "file") {
                    val path = uri.path ?: return false
                    File(path)
                } else {
                    File(filePathOrUriString)
                }
                val canonicalTarget = targetFile.canonicalPath
                if (isProtectedInternalPath(canonicalTarget, dataDirCanonical)) {
                    Log.w(BDPlugin.TAG, "Refusing to open protected internal file: $canonicalTarget")
                    return false
                }
                if (task != null && !task.isUriTask()) {
                    val expectedCanonical = File(task.filePath(activity.applicationContext)).canonicalPath
                    if (canonicalTarget != expectedCanonical) {
                        Log.w(
                            BDPlugin.TAG,
                            "Refusing to open file $canonicalTarget that does not match task path $expectedCanonical"
                        )
                        return false
                    }
                }
                getUriForFile(activity, providerAuthority, targetFile)
            }

            else -> {
                Log.w(BDPlugin.TAG, "Unsupported URI scheme for openFile: ${uri.scheme}")
                return false
            }
        }
        intent.setDataAndType(contentUri, mimeType)
        intent.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION
        )
        activity.startActivity(intent)
        return true
    } catch (e: Exception) {
        Log.i(BDPlugin.TAG, "Failed to open file $filePathOrUriString: $e")
    }
    return false
}
