package com.bbflight.background_downloader

import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.util.Log
import androidx.core.content.FileProvider.getUriForFile
import androidx.preference.PreferenceManager
import com.bbflight.background_downloader.TaskRunner.Companion.TAG
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CompletableDeferred
import java.io.File
import java.net.URLDecoder
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager
import kotlin.io.path.Path
import kotlin.io.path.pathString

/**
 * Returns `true` if [context] belongs to a debuggable application build.
 */
fun isDebuggableApp(context: Context): Boolean =
    (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

/**
 * Creates a plugin-scoped [SSLSocketFactory] with a custom [X509TrustManager] that accepts all
 * certificates, ONLY when [isDebuggable] is `true`. Returns `null` in release builds without
 * mutating [HttpsURLConnection.getDefaultSSLSocketFactory].
 */
internal fun createUntrustedSslSocketFactory(isDebuggable: Boolean): SSLSocketFactory? {
    if (!isDebuggable) {
        return null
    }
    val trustAllCerts = arrayOf<TrustManager>(
        @SuppressLint("CustomX509TrustManager")
        object : X509TrustManager {
            @SuppressLint("TrustAllX509TrustManager")
            override fun checkClientTrusted(
                chain: Array<java.security.cert.X509Certificate>,
                authType: String
            ) {
            }

            @SuppressLint("TrustAllX509TrustManager")
            override fun checkServerTrusted(
                chain: Array<java.security.cert.X509Certificate>,
                authType: String
            ) {
            }

            override fun getAcceptedIssuers(): Array<java.security.cert.X509Certificate> {
                return arrayOf()
            }
        }
    )
    val sslContext = SSLContext.getInstance("TLS")
    sslContext.init(null, trustAllCerts, java.security.SecureRandom())
    return sslContext.socketFactory
}

/**
 * Configures a plugin-scoped X509 TrustManager that accepts all certificates for debuggable builds.
 * Does NOT modify the process-wide [HttpsURLConnection] default SSLSocketFactory.
 *
 * DO NOT CONFIGURE THE DOWNLOADER TO BYPASS CERTIFICATE VALIDATION IN RELEASE
 */
fun acceptUntrustedCertificates(context: Context) {
    if (!isDebuggableApp(context)) {
        Log.e(
            BDPlugin.TAG,
            "Refusing to bypass TLS certificate validation in a non-debuggable build."
        )
        return
    }
    try {
        BDPlugin.customSslSocketFactory = createUntrustedSslSocketFactory(isDebuggable = true)
        Log.w(
            BDPlugin.TAG, "Bypassing TLS certificate validation for background_downloader\n" +
                    "Plugin HTTPS calls will NOT check the validity of the TLS certificate."
        )
    } catch (e: Exception) {
        throw RuntimeException(e)
    }
}

/**
 * Returns true if there is insufficient space to store a file of length
 * [contentLength]
 *
 * Returns false if [contentLength] <= 0
 * Returns false if configCheckAvailableSpace has not been set, or if available
 * space is greater than that setting
 * Returns true otherwise
 */
fun insufficientSpace(applicationContext: Context, contentLength: Long): Boolean {
    if (contentLength <= 0) {
        return false
    }
    val checkValue = PreferenceManager.getDefaultSharedPreferences(applicationContext)
        .getInt(BDPlugin.keyConfigCheckAvailableSpace, 0)
    if (checkValue <= 0) {
        return false
    }
    val path = Environment.getDataDirectory()
    val stat = StatFs(path.path)
    val available = stat.blockSizeLong * stat.availableBlocksLong
    return hasInsufficientSpace(
        availableBytes = available,
        trackedRemainingBytes = BDPlugin.remainingBytesToDownload.values,
        contentLength = contentLength,
        requiredFreeSpaceMb = checkValue
    )
}

internal fun hasInsufficientSpace(
    availableBytes: Long,
    trackedRemainingBytes: Collection<Long>,
    contentLength: Long,
    requiredFreeSpaceMb: Int
): Boolean {
    if (contentLength <= 0 || requiredFreeSpaceMb <= 0) {
        return false
    }
    var sum = 0L
    for (bytes in trackedRemainingBytes) {
        if (bytes > 0) {
            sum += bytes
        }
    }
    return availableBytes - (sum + contentLength) < (requiredFreeSpaceMb.toLong() shl 20)
}

/**
 * Parses the range in a Range header, and returns a Pair representing
 * the range. The format needs to be "bytes=10-20"
 *
 * A missing lower range is substituted with 0L, and a missing upper
 * range with null.  If the string cannot be parsed, returns (0L, null)
 */
fun parseRange(rangeStr: String): Pair<Long, Long?> {
    val regex = Regex("""bytes=(\d*)-(\d*)""")
    val match = regex.find(rangeStr) ?: return Pair(0, null)
    val start = match.groupValues[1].toLongOrNull() ?: 0L
    val end = match.groupValues[2].toLongOrNull()
    return Pair(start, end)
}

/**
 * Returns the content length extracted from the [responseHeaders], or from
 * the [task] headers
 */
fun getContentLength(responseHeaders: Map<String, List<String>>, task: Task): Long {
    // if response provides contentLength, return it
    val contentLength = responseHeaders["Content-Length"]?.get(0)?.toLongOrNull()
        ?: responseHeaders["content-length"]?.get(0)?.toLongOrNull()
        ?: -1L
    if (contentLength != -1L) {
        return contentLength
    }
    // try extracting it from Range header
    val taskRangeHeader = task.headers["Range"] ?: task.headers["range"] ?: ""
    val taskRange = parseRange(taskRangeHeader)
    if (taskRange.second != null) {
        val rangeLength = taskRange.second!! - taskRange.first + 1L
        Log.d(TAG, "TaskId ${task.taskId} contentLength set to $rangeLength based on Range header")
        return rangeLength
    }
    // try extracting it from a special "Known-Content-Length" header
    val knownLength = (task.headers["Known-Content-Length"]?.toLongOrNull()
        ?: task.headers["known-content-length"]?.toLongOrNull()
        ?: -1)
    if (knownLength != -1L) {
        Log.d(
            TAG,
            "TaskId ${task.taskId} contentLength set to $knownLength based on Known-Content-Length header"
        )
    } else {
        Log.d(TAG, "TaskId ${task.taskId} contentLength undetermined")
    }
    return knownLength
}


/**
 * Return the path to the baseDir for this [baseDirectory], or null if path could not be reached
 *
 * Null only happens if external storage is requested but not available
 */
fun baseDirPath(context: Context, baseDirectory: BaseDirectory): String? {
    val useExternalStorage = PreferenceManager.getDefaultSharedPreferences(context)
        .getInt(BDPlugin.keyConfigUseExternalStorage, -1) == 0
    val baseDirPath: String
    if (!useExternalStorage) {
        if (Build.VERSION.SDK_INT >= 26) {
            baseDirPath = when (baseDirectory) {
                BaseDirectory.applicationDocuments -> Path(
                    context.dataDir.path, "app_flutter"
                ).pathString

                BaseDirectory.temporary -> context.cacheDir.path
                BaseDirectory.applicationSupport -> context.filesDir.path
                BaseDirectory.applicationLibrary -> Path(
                    context.filesDir.path, "Library"
                ).pathString

                BaseDirectory.root -> ""
            }
        } else {
            baseDirPath = when (baseDirectory) {
                BaseDirectory.applicationDocuments -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    "${context.dataDir.path}/app_flutter"
                } else {
                    "${context.applicationInfo.dataDir}/app_flutter"
                }

                BaseDirectory.temporary -> context.cacheDir.path
                BaseDirectory.applicationSupport -> context.filesDir.path
                BaseDirectory.applicationLibrary -> "${context.filesDir.path}/Library"
                BaseDirectory.root -> ""
            }
        }
    } else {
        // external storage variant
        val externalStorageDirectory = context.getExternalFilesDir(null)
        val externalCacheDirectory = context.externalCacheDir
        if (externalStorageDirectory == null || externalCacheDirectory == null) {
            Log.e(TAG, "Could not access external storage")
            return null
        }
        baseDirPath = when (baseDirectory) {
            BaseDirectory.applicationDocuments -> externalStorageDirectory.path
            BaseDirectory.temporary -> externalCacheDirectory.path
            BaseDirectory.applicationSupport -> "${externalStorageDirectory.path}/Support"
            BaseDirectory.applicationLibrary -> "${externalStorageDirectory.path}/Library"
            BaseDirectory.root -> ""
        }
    }
    return baseDirPath
}

fun getBasenameWithoutExtension(file: File): String {
    val fileName = file.name
    val extension = file.extension
    return fileName.substringBeforeLast(".$extension")
}

/**
 * Returns the Uri for the given [filePath], or null if not allowed/possible
 */
fun getUriFromFilePath(context: Context, filePath: String): String? {
    try {
        val contentUri = getUriForFile(
            context,
            context.packageName + ".com.bbflight.background_downloader.fileprovider",
            File(filePath)
        )
        return contentUri.toString()
    } catch (e: Exception) {
        Log.i(BDPlugin.TAG, "Failed to get Uri for file $filePath: $e")
        return null
    }
}

private val controlCharsRegEx = Regex("""[\u0000-\u001F\u007F]""")

private val redirectSafeHeaders = setOf(
    "accept",
    "accept-charset",
    "accept-encoding",
    "accept-language",
    "cache-control",
    "content-encoding",
    "content-language",
    "content-length",
    "content-type",
    "if-match",
    "if-modified-since",
    "if-none-match",
    "if-range",
    "if-unmodified-since",
    "pragma",
    "range",
    "user-agent",
)

/**
 * Returns `true` if [urlString] parses as an `http` or `https` URL with a non-empty host.
 */
fun isValidHttpUrl(urlString: String): Boolean {
    return try {
        val parsed = java.net.URL(urlString)
        val scheme = parsed.protocol?.lowercase()
        (scheme == "http" || scheme == "https") && !parsed.host.isNullOrEmpty()
    } catch (_: Exception) {
        false
    }
}

private fun effectivePort(url: java.net.URL): Int =
    if (url.port != -1) url.port else url.defaultPort

/**
 * Returns `true` if [a] and [b] share the same scheme, host, and effective port (RFC 6454).
 */
fun isSameOrigin(a: java.net.URL, b: java.net.URL): Boolean =
    a.protocol.equals(b.protocol, ignoreCase = true) &&
        a.host.equals(b.host, ignoreCase = true) &&
        effectivePort(a) == effectivePort(b)

/**
 * Returns `true` if [headerName] is a standard non-credential header safe to forward across
 * cross-origin redirects.
 */
fun isRedirectSafeHeader(headerName: String): Boolean =
    redirectSafeHeaders.contains(headerName.lowercase())

/**
 * Strips `Authorization`, `Cookie`, and custom authentication headers when crossing origins.
 */
fun filterCrossOriginRedirectHeaders(headers: Map<String, String>): Map<String, String> =
    headers.filterKeys { isRedirectSafeHeader(it) }

private val userInfoRegEx = Regex("""^([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@]+@""")

/**
 * Redacts userinfo credentials, query parameter values, and fragments from [url] for safe logging
 * and exception descriptions.
 */
fun redactUrl(url: String): String {
    val hashIndex = url.indexOf('#')
    val withoutFragment = if (hashIndex == -1) url else url.substring(0, hashIndex)
    val fragmentSuffix = if (hashIndex == -1) "" else "#<redacted>"
    val qIndex = withoutFragment.indexOf('?')
    val basePart = (if (qIndex == -1) withoutFragment else withoutFragment.substring(0, qIndex))
        .replaceFirst(userInfoRegEx, "$1<redacted>@")
    if (qIndex == -1) {
        return "$basePart$fragmentSuffix"
    }
    val queryPart = withoutFragment.substring(qIndex + 1)
    if (queryPart.isEmpty()) {
        return "$basePart?$fragmentSuffix"
    }
    val redactedQuery = queryPart.split('&').joinToString("&") { pair ->
        val eq = pair.indexOf('=')
        if (eq == -1) pair else "${pair.substring(0, eq)}=<redacted>"
    }
    return "$basePart?$redactedQuery$fragmentSuffix"
}

/**
 * Replaces every value in [map] with `"<redacted>"`.
 */
fun redactMapValues(map: Map<String, String>): Map<String, String> =
    map.mapValues { "<redacted>" }

const val maxErrorBodyBytes = 256 * 1024 // 256 KB
const val maxResponseBodyBytes = 10 * 1024 * 1024 // 10 MB

/**
 * Reads up to [maxBytes] bytes from [inputStream] and decodes them as UTF-8 (replacing invalid
 * byte sequences rather than crashing or allocating unbounded heap memory).
 */
fun readBoundedUtf8String(inputStream: java.io.InputStream?, maxBytes: Int = maxResponseBodyBytes): String? {
    if (inputStream == null || maxBytes <= 0) {
        return null
    }
    return inputStream.use { stream ->
        val out = java.io.ByteArrayOutputStream(minOf(maxBytes, 8192))
        val buffer = ByteArray(8192)
        var remaining = maxBytes
        while (remaining > 0) {
            val read = stream.read(buffer, 0, minOf(buffer.size, remaining))
            if (read == -1) {
                break
            }
            out.write(buffer, 0, read)
            remaining -= read
        }
        String(out.toByteArray(), Charsets.UTF_8)
    }
}

/**
 * Strips ASCII control characters (`0x00`–`0x1F`, `0x7F`), including `\r` and `\n`,
 * to prevent HTTP / multipart header injection.
 */
fun sanitizeHeaderValue(value: String): String =
    controlCharsRegEx.replace(value, "").trim()

/**
 * Generates an unpredictable per-request multipart boundary using [java.security.SecureRandom].
 */
fun generateMultipartBoundary(): String {
    val bytes = ByteArray(24)
    java.security.SecureRandom().nextBytes(bytes)
    val hex = bytes.joinToString("") { "%02x".format(it) }
    return "-----background_downloader-$hex"
}
private val illegalFilenameCharsRegEx = Regex("""[:<>"|?*]""")
private val trailingDotsAndSpacesRegEx = Regex("""[. ]+$""")
private val onlyUnderscoresOrDotsRegEx = Regex("""^[_.]+$""")
private val windowsReservedNameRegEx =
    Regex("""^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$""", RegexOption.IGNORE_CASE)

/**
 * Sanitizes an untrusted [rawFilename] into a safe single-segment filename.
 *
 * Normalizes `\` to `/`, extracts only the basename after the final `/`, strips control
 * characters and trailing dots/spaces, replaces reserved filesystem/delimiter characters
 * (`:`, `<`, `>`, `"`, `|`, `?`, `*`) with `_`, and rejects empty strings, `.`, `..`, and
 * Windows reserved device names (returning `""` if nothing safe remains).
 */
fun sanitizeFilename(rawFilename: String): String {
    if (rawFilename == "?") {
        return ""
    }
    var s = rawFilename.replace('\\', '/')
    val lastSlash = s.lastIndexOf('/')
    if (lastSlash != -1) {
        s = s.substring(lastSlash + 1)
    }
    s = controlCharsRegEx.replace(s, "").trim()
    s = illegalFilenameCharsRegEx.replace(s, "_")
    s = trailingDotsAndSpacesRegEx.replaceFirst(s, "")
    if (s.isEmpty() ||
        s == "." ||
        s == ".." ||
        onlyUnderscoresOrDotsRegEx.matches(s) ||
        windowsReservedNameRegEx.matches(s)
    ) {
        return ""
    }
    return s
}

/**
 * Returns `true` if [file] resolves strictly inside [baseDir] after canonicalization.
 */
fun isFileWithinDirectory(file: File, baseDir: File): Boolean {
    return try {
        val canonicalBase = baseDir.canonicalPath
        val canonicalFile = file.canonicalPath
        val prefix =
            if (canonicalBase.endsWith(File.separator)) canonicalBase else "$canonicalBase${File.separator}"
        canonicalFile.startsWith(prefix)
    } catch (_: Exception) {
        false
    }
}

/**
 * Returns `true` if [dir] resolves to [baseDir] or a subdirectory strictly inside it.
 */
fun isDirectoryWithinOrEqual(dir: File, baseDir: File): Boolean {
    return try {
        val canonicalBase = baseDir.canonicalPath
        val canonicalDir = dir.canonicalPath
        val prefix =
            if (canonicalBase.endsWith(File.separator)) canonicalBase else "$canonicalBase${File.separator}"
        canonicalDir == canonicalBase || canonicalDir.startsWith(prefix)
    } catch (_: Exception) {
        false
    }
}

/**
 * Suggests a filename based on response headers and a URL. If none can be derived, returns ""
 *
 * @param responseHeaders The response headers map.
 * @param url             The URL the file would be downloaded from.
 * @return A suggested filename, derived from the headers or the URL.
 */
fun suggestFilename(responseHeaders: Map<String, List<String>>, url: String): String {
    try {
        val disposition = (responseHeaders["Content-Disposition"]
            ?: responseHeaders["content-disposition"])?.get(0)
        if (disposition != null) {
            // Try filename*=UTF-8'language'"encodedFilename"
            val encodedFilenameRegEx =
                Regex("""filename\*=\s*([^']+)'([^']*)'(?:"([^"]+)"|([^;]+))""", RegexOption.IGNORE_CASE)
            var match = encodedFilenameRegEx.find(disposition)
            val rawEncoded = (match?.groupValues?.getOrNull(3)?.ifEmpty { null }
                ?: match?.groupValues?.getOrNull(4))?.trim()
            if (match != null && match.groupValues[1].isNotEmpty() && !rawEncoded.isNullOrEmpty()) {
                try {
                    val decoded = if (match.groupValues[1].uppercase() == "UTF-8") {
                        URLDecoder.decode(rawEncoded, "UTF-8")
                    } else {
                        rawEncoded
                    }
                    val sanitized = sanitizeFilename(decoded)
                    if (sanitized.isNotEmpty()) {
                        return sanitized
                    }
                } catch (_: IllegalArgumentException) {
                    Log.d(
                        TAG,
                        "Could not interpret suggested filename (UTF-8 url encoded) $rawEncoded"
                    )
                }
            }
            // Try filename="filename" or filename=filename
            val plainFilenameRegEx =
                Regex("""filename=\s*(?:"([^"]+)"|([^;]+))""", RegexOption.IGNORE_CASE)
            match = plainFilenameRegEx.find(disposition)
            val rawPlain = (match?.groupValues?.getOrNull(1)?.ifEmpty { null }
                ?: match?.groupValues?.getOrNull(2))?.trim()
            if (!rawPlain.isNullOrEmpty()) {
                val sanitized = sanitizeFilename(rawPlain)
                if (sanitized.isNotEmpty()) {
                    return sanitized
                }
            }
        }
    } catch (_: Throwable) {
    }
    // Try filename derived from last path segment of the url
    try {
        val uri = Uri.parse(url)
        return sanitizeFilename(getFilenameFromUri(uri))
    } catch (_: Throwable) {
    }
    return "" // Default fallback
}

/**
 * Returns the filename from the given [uri]
 *
 * Returns "" if not possible
 *
 * Slightly modified from lastPathSegment to account for possible subdirs in that last segment
 * (e.g. '/primary:Documents/dog-drawing.jpg' will have 'Documents/dog-drawing.jpg' as last path
 * segment, not 'dog-drawing.jpg')
 */
fun getFilenameFromUri(uri: Uri): String {
    val lastPathSegment = uri.lastPathSegment
    if (lastPathSegment != null) {
        val lastSlashIndex = lastPathSegment.lastIndexOf("/")
        val filename =
            if (lastSlashIndex != -1) lastPathSegment.substring(lastSlashIndex + 1) else lastPathSegment
        return filename
    }
    return ""
}

// Helper extension to filter out null values from Maps
fun <K, V> Map<K, V>?.filterNotNull(): Map<K, V> {
    return this?.filter { (key, value) -> key != null && value != null } ?: emptyMap()
}

/**
 * Simple Flutter result handler, completes the [completer] with true if the result of the
 * method call is true, and false otherwise
 */
class FlutterBooleanResultHandler(private val completer: CompletableDeferred<Boolean>) :
    MethodChannel.Result {

    override fun success(result: Any?) {
        completer.complete(result == true)
    }

    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
        Log.i(BDPlugin.TAG, "Flutter result error $errorCode: $errorMessage")
        completer.complete(false)
    }

    override fun notImplemented() {
        Log.i(BDPlugin.TAG, "Flutter method not implemented")
        completer.complete(false)
    }
}

/**
 * Flutter result handler, completes the [completer] with the result of the method call
 */
class FlutterResultHandler<T>(private val completer: CompletableDeferred<T?>) :
    MethodChannel.Result {

    override fun success(result: Any?) {
        @Suppress("UNCHECKED_CAST")
        val castedResult = result as? T?
        completer.complete(castedResult)
    }

    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
        Log.i(BDPlugin.TAG, "Flutter result error $errorCode: $errorMessage")
        completer.complete(null)
    }

    override fun notImplemented() {
        Log.i(BDPlugin.TAG, "Flutter method not implemented")
        completer.complete(null)
    }
}
