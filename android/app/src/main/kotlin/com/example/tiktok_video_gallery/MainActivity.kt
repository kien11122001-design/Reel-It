package com.example.tiktok_video_gallery

import android.app.RecoverableSecurityException
import android.content.ClipData
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import android.os.Environment
import android.provider.DocumentsContract
import androidx.core.content.FileProvider
import java.io.File
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import java.util.concurrent.Executors
import java.io.ByteArrayOutputStream
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val REQUEST_RENAME = 4081
        private const val REQUEST_FOLDER = 4082
        private const val CHANNEL = "com.example.tiktok_video_gallery/media_actions"
    }

    private data class Rename(val uri: Uri, val name: String, val result: MethodChannel.Result)
    private var pendingRename: Rename? = null
    private var pendingFolder: MethodChannel.Result? = null
    private val folderVideos by lazy { FolderVideos(applicationContext) }
    private val folderWorker = Executors.newFixedThreadPool(2)
    private val scanWorker = Executors.newSingleThreadExecutor()

    // "primary:Movies/x" or "1234-ABCD:x" from the system picker to a real path.
    private fun treePath(uri: Uri): String? {
        val id = DocumentsContract.getTreeDocumentId(uri)
        if (uri.authority != "com.android.externalstorage.documents") return null
        val volume = id.substringBefore(':')
        val root = if (volume == "primary") Environment.getExternalStorageDirectory().path
        else "/storage/$volume"
        return File(root, id.substringAfter(':', "")).path
    }

    private fun shareUri(id: String): Uri =
        if (id.startsWith("file:")) FileProvider.getUriForFile(
            this, "$packageName.share", File(id.removePrefix("file:")))
        else ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, id.toLong())

    private fun rename(request: Rename, canPrompt: Boolean = true) {
        libraryWorker.execute {
            try {
                val values = ContentValues().apply {
                    put(MediaStore.Video.Media.DISPLAY_NAME, request.name)
                }
                val count = contentResolver.update(request.uri, values, null, null)
                request.result.success(count > 0)
            } catch (error: SecurityException) {
                if (canPrompt && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    runOnUiThread { requestRenameAccess(request, error) }
                } else {
                    request.result.success(false)
                }
            } catch (error: Exception) {
                request.result.success(false)
            }
        }
    }

    // Android may require write consent for a video owned by another app.
    private fun requestRenameAccess(request: Rename, error: SecurityException) {
        if (isDestroyed || isFinishing || pendingRename != null) {
            request.result.success(false)
            return
        }
        try {
            val consent = when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
                    MediaStore.createWriteRequest(contentResolver, listOf(request.uri))
                Build.VERSION.SDK_INT == Build.VERSION_CODES.Q && error is RecoverableSecurityException ->
                    error.userAction.actionIntent
                else -> {
                    request.result.success(false)
                    return
                }
            }
            pendingRename = request
            startIntentSenderForResult(consent.intentSender, REQUEST_RENAME, null, 0, 0, 0)
        } catch (error: Exception) {
            pendingRename = null
            request.result.success(false)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_FOLDER) {
            val uri = data?.data
            pendingFolder?.success(
                if (resultCode == RESULT_OK && uri != null) treePath(uri) else null)
            pendingFolder = null
            return
        }
        if (requestCode != REQUEST_RENAME) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val request = pendingRename ?: return
        pendingRename = null
        if (resultCode == RESULT_OK) rename(request, canPrompt = false)
        else request.result.success(false)
    }

    private val previewWorker = Executors.newSingleThreadExecutor()
    private val catalog = CatalogReader(this)
    private val libraryWorker = Executors.newSingleThreadExecutor()
    // Accessed only on previewWorker.
    private var previewSession: Int? = null
    private var retriever: MediaMetadataRetriever? = null

    private fun closePreview() {
        try {
            retriever?.release()
        } finally {
            retriever = null
            previewSession = null
        }
    }

    private fun previewFrame(session: Int, id: String, positionMs: Long): ByteArray? {
        if (previewSession != session) {
            closePreview()
            retriever = MediaMetadataRetriever()
            if (id.startsWith("file:")) {
                retriever!!.setDataSource(id.removePrefix("file:"))
            } else {
                retriever!!.setDataSource(this, shareUri(id))
            }
            previewSession = session
        }
        val reader = retriever ?: return null
        val time = positionMs * 1000L
        val option = MediaMetadataRetriever.OPTION_CLOSEST_SYNC
        val frame = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            reader.getScaledFrameAtTime(time, option, 240, 240)
        } else {
            val original = reader.getFrameAtTime(time, option) ?: return null
            val scale = 240f / maxOf(original.width, original.height)
            if (scale >= 1f) original else try {
                Bitmap.createScaledBitmap(original, maxOf(1, (original.width * scale).toInt()),
                    maxOf(1, (original.height * scale).toInt()), true)
            } finally {
                original.recycle()
            }
        } ?: return null
        return try {
            ByteArrayOutputStream().use { out ->
                frame.compress(Bitmap.CompressFormat.JPEG, 70, out)
                out.toByteArray()
            }
        } finally {
            frame.recycle()
        }
    }

    override fun onDestroy() {
        pendingRename?.result?.success(false)
        pendingRename = null
        previewWorker.execute { closePreview() }
        previewWorker.shutdown()
        folderWorker.shutdown()
        scanWorker.shutdown()
        libraryWorker.execute { catalog.close() }
        libraryWorker.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "fullscreen" -> {
                        val bars = WindowCompat.getInsetsController(window, window.decorView)
                        if (call.arguments == true) {
                            bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                            bars.hide(WindowInsetsCompat.Type.systemBars())
                        } else {
                            bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_DEFAULT
                            bars.show(WindowInsetsCompat.Type.systemBars())
                        }
                        result.success(null)
                    }

                    "setKeepScreenOn" -> {
                        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                        if (call.arguments == true) window.addFlags(flag)
                        else window.clearFlags(flag)
                        result.success(null)
                    }

                    "canManageMedia" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            result.success(MediaStore.canManageMedia(this))
                        } else {
                            result.success(true)
                        }
                    }

                    "requestManageMedia" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            val intent = Intent(
                                Settings.ACTION_REQUEST_MANAGE_MEDIA,
                                Uri.parse("package:$packageName")
                            )
                            startActivity(intent)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }

                    "deleteVideo" -> libraryWorker.execute {
                        val id = call.argument<String>("id")?.toLongOrNull()
                        if (id == null) {
                            result.success(false)
                            return@execute
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            MediaStore.canManageMedia(this)
                        ) {
                            try {
                                val uri = ContentUris.withAppendedId(
                                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                                    id
                                )
                                val deletedRows = contentResolver.delete(uri, null, null)
                                result.success(deletedRows > 0)
                            } catch (e: SecurityException) {
                                result.success(false)
                            }
                        } else {
                            result.success(false)
                        }
                    }

                    "shareVideo", "shareVideos" -> {
                        try {
                            val ids = call.argument<List<String>>("ids")
                                ?: listOfNotNull(call.argument<String>("id"))
                            require(ids.isNotEmpty())
                            val videos = ids.mapTo(ArrayList()) { shareUri(it) }
                            val multiple = videos.size > 1
                            val shareIntent = Intent(if (multiple) Intent.ACTION_SEND_MULTIPLE else Intent.ACTION_SEND).apply {
                                type = "video/*"
                                if (multiple) {
                                    putParcelableArrayListExtra(Intent.EXTRA_STREAM, videos)
                                } else {
                                    putExtra(Intent.EXTRA_STREAM, videos.first())
                                    call.argument<String>("title")?.let { putExtra(Intent.EXTRA_SUBJECT, it) }
                                }
                                clipData = ClipData.newRawUri("Video", videos.first()).also { clip ->
                                    videos.drop(1).forEach { clip.addItem(ClipData.Item(it)) }
                                }
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            startActivity(Intent.createChooser(shareIntent, if (multiple) "Share videos" else "Share video"))
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }

                    "renameVideo" -> {
                        val id = call.argument<String>("id")?.toLongOrNull()
                        val name = call.argument<String>("newName")?.trim()
                        if (id == null || name.isNullOrEmpty()) {
                            result.success(false)
                        } else {
                            val uri = ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, id)
                            rename(Rename(uri, name, result))
                        }
                    }

                    "catalogPage", "catalogDelta", "videoIds", "catalogRevision", "closeCatalog" -> libraryWorker.execute {
                        try {
                            when (call.method) {
                                "videoIds" -> result.success(catalog.videoIds())
                                "catalogDelta" -> result.success(catalog.page("date", (call.arguments as Number).toLong()))
                                "catalogRevision" -> result.success(catalog.revision())
                                "catalogPage" -> result.success(catalog.page(call.arguments as String?))
                                else -> {
                                    catalog.close()
                                    result.success(null)
                                }
                            }
                        } catch (e: Exception) {
                            catalog.close()
                            result.error("media_query", e.message, null)
                        }
                    }

                    "videoSizes" -> libraryWorker.execute {
                        try {
                            val sizes = HashMap<String, Long>()
                            val columns = arrayOf(MediaStore.Video.Media._ID, MediaStore.Video.Media.SIZE)
                            contentResolver.query(MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                                columns, null, null, null)?.use { cursor ->
                                while (cursor.moveToNext()) sizes[cursor.getString(0)] = cursor.getLong(1)
                            }
                            result.success(sizes)
                        } catch (e: Exception) {
                            result.error("media_query", e.message, null)
                        }
                    }

                    "getVideoFrame" -> {
                        val session = call.argument<Int>("session")
                        val id = call.argument<String>("id")
                        val ms = call.argument<Number>("positionMs")?.toLong()
                        if (session == null || id == null || ms == null) {
                            result.success(null)
                        } else previewWorker.execute {
                            try {
                                result.success(previewFrame(session, id, ms))
                            } catch (e: Exception) {
                                closePreview()
                                result.success(null)
                            }
                        }
                    }

                    "endFrameSession" -> previewWorker.execute {
                        if (previewSession == call.arguments) closePreview()
                        result.success(null)
                    }

                    "hasAllFiles" -> result.success(
                        Build.VERSION.SDK_INT < 30 || Environment.isExternalStorageManager())

                    "requestAllFiles" -> {
                        if (Build.VERSION.SDK_INT >= 30) {
                            startActivity(Intent(
                                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                Uri.parse("package:$packageName")))
                        }
                        result.success(null)
                    }

                    "pickFolder" -> {
                        if (pendingFolder != null) {
                            result.success(null)
                        } else {
                            pendingFolder = result
                            startActivityForResult(
                                Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), REQUEST_FOLDER)
                        }
                    }

                    "scanFolders" -> scanWorker.execute {
                        try {
                            result.success(folderVideos.scan(
                                call.argument<List<String>>("folders") ?: emptyList()))
                        } catch (e: Exception) {
                            result.error("folder_scan", e.message, null)
                        }
                    }

                    "fileThumbnail" -> folderWorker.execute {
                        val path = call.argument<String>("path")!!
                        result.success(folderVideos.thumbnail(path, call.argument<Int>("size")!!))
                    }

                    else -> result.notImplemented()
                }
            }
    }
}
