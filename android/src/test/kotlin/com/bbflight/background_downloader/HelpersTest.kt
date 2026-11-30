package com.bbflight.background_downloader

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import javax.net.ssl.HttpsURLConnection

class HelpersTest {

    @Test
    fun sanitizeFilenameNeutralizesTraversalAndIllegalCharacters() {
        assertEquals("com.app.plist", sanitizeFilename("../../Library/Preferences/com.app.plist"))
        assertEquals("evil.dll", sanitizeFilename("""..\..\Windows\System32\evil.dll"""))
        assertEquals("", sanitizeFilename("../.."))
        assertEquals("", sanitizeFilename("."))
        assertEquals("", sanitizeFilename("?"))
        assertEquals("", sanitizeFilename(":::"))
        assertEquals(
            "installer.exe_Zone.Identifier",
            sanitizeFilename("installer.exe:Zone.Identifier")
        )
        assertEquals("C_evil.dll", sanitizeFilename("C:evil.dll"))
        assertEquals("report.pdf", sanitizeFilename("report\u0000\u001f.pdf"))
        assertEquals("trailing", sanitizeFilename("trailing. . "))
        assertEquals("", sanitizeFilename("CON"))
        assertEquals("", sanitizeFilename("con.txt"))
        assertEquals("", sanitizeFilename("NUL"))
        assertEquals("", sanitizeFilename("COM1.log"))
        assertEquals("", sanitizeFilename("LPT9"))
    }

    @Test
    fun suggestFilenameSanitizesContentDispositionHeaders() {
        val traversalHeaders = mapOf(
            "Content-Disposition" to listOf("attachment; filename*=UTF-8''..%2F..%2Fshared_prefs%2Fprefs.xml")
        )
        assertEquals("prefs.xml", suggestFilename(traversalHeaders, "https://example.com/"))

        val unquotedWithParams = mapOf(
            "Content-Disposition" to listOf("attachment; filename=report.pdf; size=1024")
        )
        assertEquals("report.pdf", suggestFilename(unquotedWithParams, "https://example.com/"))

        val adsHeader = mapOf(
            "Content-Disposition" to listOf("""attachment; filename="installer.exe:Zone.Identifier"""")
        )
        assertEquals(
            "installer.exe_Zone.Identifier",
            suggestFilename(adsHeader, "https://example.com/")
        )
    }

    @Test
    fun isFileWithinDirectoryBlocksEscapes() {
        val baseDir = Files.createTempDirectory("bgd_helpers_test_").toFile()
        try {
            assertTrue(isFileWithinDirectory(File(baseDir, "sub/file.txt"), baseDir))
            assertFalse(isFileWithinDirectory(File(baseDir, "../outside.txt"), baseDir))
            assertTrue(isDirectoryWithinOrEqual(baseDir, baseDir))
            assertTrue(isDirectoryWithinOrEqual(File(baseDir, "nested"), baseDir))
            assertFalse(isDirectoryWithinOrEqual(File(baseDir, ".."), baseDir))
        } finally {
            baseDir.deleteRecursively()
        }
    }

    @Test
    fun untrustedSslSocketFactoryRequiresDebuggableAndNeverMutatesGlobalDefault() {
        val originalDefault = HttpsURLConnection.getDefaultSSLSocketFactory()
        assertNull(createUntrustedSslSocketFactory(isDebuggable = false))
        val debugFactory = createUntrustedSslSocketFactory(isDebuggable = true)
        assertNotNull(debugFactory)
        assertSame(originalDefault, HttpsURLConnection.getDefaultSSLSocketFactory())
    }

    @Test
    fun openFileProtectionBlocksInternalAppAndPluginPaths() {
        val dataDir = "/data/user/0/com.example.app"
        assertTrue(isProtectedInternalPath("$dataDir/shared_prefs/prefs.xml", dataDir))
        assertTrue(isProtectedInternalPath("$dataDir/databases/app.db", dataDir))
        assertTrue(isProtectedInternalPath("$dataDir/code_cache/x", dataDir))
        assertTrue(isProtectedInternalPath("$dataDir/no_backup/secret.key", dataDir))
        assertTrue(
            isProtectedInternalPath(
                "$dataDir/files/backgroundDownloaderTaskRecords/t1",
                dataDir
            )
        )
        assertFalse(isProtectedInternalPath("$dataDir/files/downloads/report.pdf", dataDir))
        assertFalse(isProtectedInternalPath("$dataDir/cache/report.pdf", dataDir))

        assertTrue(isProtectedProviderUriPath("/files_path/backgroundDownloaderPausedTasks/t1"))
        assertTrue(isProtectedProviderUriPath("/files_path/../shared_prefs/prefs.xml"))
        assertFalse(isProtectedProviderUriPath("/files_path/downloads/report.pdf"))
    }

    @Test
    fun multipartBoundaryIsRandomAndHeaderSanitizerStripsControlCharacters() {
        val b1 = generateMultipartBoundary()
        val b2 = generateMultipartBoundary()
        assertNotEquals("-----background_downloader-akjhfw281onqciyhnIk", b1)
        assertNotEquals(b1, b2)
        assertTrue(b1.length >= 75)
        assertEquals(
            "text/plainX-Injected: 1",
            sanitizeHeaderValue("text/plain\r\nX-Injected: 1\u0000\u007f")
        )
    }

    @Test
    fun readBoundedUtf8StringCapsBytesAndHandlesInvalidUtf8() {
        val raw = byteArrayOf(0xFF.toByte(), 0x41, 0x42, 0x43, 0x44, 0x45, 0x46)
        val result = readBoundedUtf8String(raw.inputStream(), maxBytes = 4)
        assertNotNull(result)
        assertTrue(result!!.contains("ABC"))
        assertFalse(result.contains("DEF"))
    }

    @Test
    fun redirectHelpersValidateUrlSchemesOriginsAndStripCrossOriginAuthHeaders() {
        assertTrue(isValidHttpUrl("https://example.com/file.zip"))
        assertTrue(isValidHttpUrl("http://127.0.0.1:8080/test"))
        assertFalse(isValidHttpUrl("file:///etc/passwd"))
        assertFalse(isValidHttpUrl("ftp://example.com/file"))
        assertFalse(isValidHttpUrl("javascript:alert(1)"))

        assertTrue(
            isSameOrigin(
                java.net.URL("https://Example.com/a"),
                java.net.URL("https://example.com:443/b")
            )
        )
        assertFalse(
            isSameOrigin(
                java.net.URL("https://example.com/a"),
                java.net.URL("http://example.com/a")
            )
        )
        assertFalse(
            isSameOrigin(
                java.net.URL("https://api.example.com/a"),
                java.net.URL("https://cdn.example.com/a")
            )
        )

        val filtered = filterCrossOriginRedirectHeaders(
            mapOf(
                "Authorization" to "Bearer secret",
                "X-API-Key" to "k123",
                "Cookie" to "sid=1",
                "Range" to "bytes=0-99",
                "User-Agent" to "TestAgent"
            )
        )
        assertFalse(filtered.containsKey("Authorization"))
        assertFalse(filtered.containsKey("X-API-Key"))
        assertFalse(filtered.containsKey("Cookie"))
        assertEquals("bytes=0-99", filtered["Range"])
        assertEquals("TestAgent", filtered["User-Agent"])
    }

    @Test
    fun redactHelpersAndNotificationSinglePassReplacementPreventLeakage() {
        val redacted = redactUrl("https://alice:secretPass@example.com/dl?token=abc123&id=7#frag")
        assertEquals("https://<redacted>@example.com/dl?token=<redacted>&id=<redacted>#<redacted>", redacted)

        val task = Task(
            taskId = "t-sec11",
            url = "https://example.com/dl?sig=secretSig",
            filename = "evil_{metadata}_$1.pdf",
            headers = mapOf("Authorization" to "Bearer secretJwt"),
            fields = mapOf("api_secret" to "hiddenField"),
            baseDirectory = BaseDirectory.applicationDocuments,
            group = "default",
            updates = Updates.status,
            metaData = "INTERNAL_SECRET_METADATA",
            displayName = "Report",
            taskType = "DownloadTask"
        )
        val str = task.toString()
        assertFalse(str.contains("secretSig"))
        assertFalse(str.contains("secretJwt"))
        assertFalse(str.contains("hiddenField"))
        assertTrue(str.contains("sig=<redacted>"))

        // {filename} containing {metadata} or $1 must NOT expand {metadata} or fail regex replacement!
        val rendered = NotificationService.replaceTokens(
            input = "Downloading {filename} ({progress})",
            task = task,
            progress = 0.42
        )
        assertEquals("Downloading evil_{metadata}_$1.pdf (42%)", rendered)
        assertFalse(rendered.contains("INTERNAL_SECRET_METADATA"))
    }

    @Test
    fun hasInsufficientSpaceIgnoresNegativeTrackedBytesAndChecksThreshold() {
        assertTrue(BDPlugin.remainingBytesToDownload is java.util.concurrent.ConcurrentHashMap)
        assertFalse(
            hasInsufficientSpace(
                availableBytes = 100L shl 20,
                trackedRemainingBytes = listOf(10L shl 20),
                contentLength = -1L,
                requiredFreeSpaceMb = 50
            )
        )
        // Negative tracked bytes must not inflate available space
        assertTrue(
            hasInsufficientSpace(
                availableBytes = 60L shl 20,
                trackedRemainingBytes = listOf(-(50L shl 20), 5L shl 20),
                contentLength = 10L shl 20,
                requiredFreeSpaceMb = 50
            )
        )
        assertFalse(
            hasInsufficientSpace(
                availableBytes = 100L shl 20,
                trackedRemainingBytes = listOf(10L shl 20),
                contentLength = 20L shl 20,
                requiredFreeSpaceMb = 50
            )
        )
    }
}
