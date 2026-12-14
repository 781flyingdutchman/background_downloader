package com.bbflight.background_downloader

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@Serializable
data class Holder(val dir: BaseDirectory)


class SerializationTest {

    @Test
    fun encodeEnum() {
        var enc = bdJson.encodeToString(Holder(BaseDirectory.applicationDocuments))
        assertEquals("{\"dir\":0}", enc)
        enc = bdJson.encodeToString(Holder(BaseDirectory.applicationLibrary))
        assertEquals("{\"dir\":3}", enc)
        val dec = bdJson.decodeFromString<Holder>(enc)
        assertEquals(BaseDirectory.applicationLibrary, dec.dir)
    }

    @Test
    fun ignoreUnknownKeysTest() {
        val jsonWithUnknownKeys = "{\"dir\":0,\"unknownField\":123,\"anotherUnknown\":\"xyz\"}"
        val dec = bdJson.decodeFromString<Holder>(jsonWithUnknownKeys)
        assertEquals(BaseDirectory.applicationDocuments, dec.dir)
    }

    @Test
    fun encodeTaskAlwaysEmitsCreationTimeAndTaskId() {
        // Loop briefly so at least some tasks encode within the same millisecond
        // as creationTime (when creationTime == System.currentTimeMillis()).
        repeat(200) {
            val now = System.currentTimeMillis()
            val task = Task(
                url = "https://example.com/file.bin",
                filename = "file.bin",
                headers = emptyMap(),
                baseDirectory = BaseDirectory.applicationDocuments,
                group = "default",
                updates = Updates.status,
                creationTime = now,
                taskType = "DownloadTask"
            )
            val json = bdJson.encodeToString(task)
            val obj = bdJson.parseToJsonElement(json).jsonObject
            assertTrue("JSON missing creationTime: $json", obj.containsKey("creationTime"))
            assertTrue("JSON missing taskId: $json", obj.containsKey("taskId"))
            val decoded = bdJson.decodeFromString<Task>(json)
            assertEquals(now, decoded.creationTime)
            assertEquals(task.taskId, decoded.taskId)
        }
    }

}
