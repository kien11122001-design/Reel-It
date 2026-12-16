 package com.example.tiktok_video_gallery

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import androidx.core.content.FileProvider
import java.io.ByteArrayOutputStream
import java.io.File

/** Separate class so it cannot clash with a plugin's FileProvider. */
class ShareProvider : FileProvider()

/** Reads videos the media library skips: those under .nomedia or dot folders. */
class FolderVideos(private val context: Context) {
    private val extensions = setOf("mp4", "mkv", "mov", "webm", "3gp", "avi", "m4v")
    private val cache = HashMap<String, Map<String, Any?>>()

    private fun isHidden(dir: File): Boolean =
        generateSequence(dir) { it.parentFile }
            .any { it.name.startsWith(".") || File(it, ".nomedia").exists() }

    fun scan(folders: List<String>): List<Map<String, Any?>> {
        val found = LinkedHashMap<String, Map<String, Any?>>()
        for (folder in folders) {
            File(folder).walkTopDown().onFail { _, _ -> }.forEach { file ->
                if (file.isFile && file.extension.lowercase() in extensions &&
                    isHidden(file.parentFile!!)
                ) {
                    found[file.path] = row(file)
                }
            }
        }
        return found.values.toList()
    }

    private fun row(file: File): Map<String, Any?> {
        val key = "${file.path}|${file.length()}|${file.lastModified()}"
        return cache.getOrPut(key) {
            var duration = 0L
            var width = 0
            var height = 0
            val reader = MediaMetadataRetriever()
            try {
                reader.setDataSource(file.path)
                fun number(k: Int) = reader.extractMetadata(k)?.toLongOrNull() ?: 0L
                duration = number(MediaMetadataRetriever.METADATA_KEY_DURATION) / 1000
                width = number(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH).toInt()
                height = number(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT).toInt()
                val turn = number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                if (turn == 90L || turn == 270L) width = height.also { height = width }
            } catch (e: Exception) {
                // Unreadable metadata: still list the file.
            } finally {
                reader.release()
            }
            val modified = file.lastModified() / 1000
            mapOf(
                "id" to "file:${file.path}", "title" to file.name, "bytes" to file.length(),
                "created" to modified, "modified" to modified, "duration" to duration,
                "width" to width, "height" to height, "mime" to "video/*",
                "folder" to file.parent!!.removePrefix("/storage/emulated/0/")
            )
        }
    }

    fun thumbnail(path: String, size: Int): ByteArray? {
        val reader = MediaMetadataRetriever()
        return try {
            reader.setDataSource(path)
            val frame = reader.getFrameAtTime(1_000_000L) ?: return null
            val scale = minOf(1f, size.toFloat() / maxOf(frame.width, frame.height))
            val small = Bitmap.createScaledBitmap(frame, maxOf(1, (frame.width * scale).toInt()),
                maxOf(1, (frame.height * scale).toInt()), true)
            ByteArrayOutputStream().use {
                small.compress(Bitmap.CompressFormat.JPEG, 75, it)
                it.toByteArray()
            }
        } catch (e: Exception) {
            null
        } finally {
            reader.release()
        }
    }
}
