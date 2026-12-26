package com.gchofficial.iptvs

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import kotlin.concurrent.thread

/** The picked file is over the caller's limit. */
internal class PlaylistTooLargeException : Exception()

/** Copies [input] to [output], giving up once it exceeds [maxBytes]. */
internal fun copyCapped(input: InputStream, output: OutputStream, maxBytes: Long) {
    val buffer = ByteArray(64 * 1024)
    var total = 0L
    while (true) {
        val read = input.read(buffer)
        if (read < 0) return
        total += read
        if (total > maxBytes) throw PlaylistTooLargeException()
        output.write(buffer, 0, read)
    }
}

/**
 * Whether [packageName] is Android TV's placeholder for a missing system app.
 * It does resolve the intent, but only to say that nothing can handle it.
 */
internal fun isStubPicker(packageName: String): Boolean =
    packageName.contains("frameworkpackagestubs")

/**
 * The system file dialog, copying the choice straight to a file.
 *
 * Not `file_selector_android`: that reads the whole file into the Java heap, on
 * the main thread, and sends it across a method channel, which a large playlist
 * on a 1 GiB television does not survive.
 */
internal class PlaylistPicker(private val activity: Activity) {
    private class Pending(
        val result: MethodChannel.Result,
        val destination: File,
        val maxBytes: Long,
    )

    private var pending: Pending? = null

    fun pick(destination: String, maxBytes: Long, result: MethodChannel.Result) {
        if (pending != null) {
            result.error("busy", "A file is already being chosen", null)
            return
        }
        // GET_CONTENT second: it is what third-party file managers answer on
        // televisions that ship without the system documents app.
        val intent = listOf(Intent.ACTION_OPEN_DOCUMENT, Intent.ACTION_GET_CONTENT)
            .map { Intent(it).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*") }
            .firstOrNull { candidate ->
                val handler = candidate.resolveActivity(activity.packageManager)
                handler != null && !isStubPicker(handler.packageName)
            }
        if (intent == null) {
            result.error("no_picker", "No app can choose files", null)
            return
        }
        pending = Pending(result, File(destination), maxBytes)
        try {
            activity.startActivityForResult(intent, REQUEST_CODE)
        } catch (e: Exception) {
            pending = null
            result.error("no_picker", e.javaClass.simpleName, null)
        }
    }

    fun onResult(resultCode: Int, data: Intent?) {
        val request = pending ?: return
        pending = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            request.result.success(null)
            return
        }
        val main = Handler(Looper.getMainLooper())
        thread(name = "playlist-import") {
            try {
                val input = activity.contentResolver.openInputStream(uri)
                    ?: throw java.io.IOException("no stream")
                input.use { from ->
                    request.destination.outputStream().use { to ->
                        copyCapped(from, to, request.maxBytes)
                    }
                }
                val name = displayName(uri)
                main.post { request.result.success(name) }
            } catch (e: PlaylistTooLargeException) {
                main.post { request.result.error("too_large", null, null) }
            } catch (e: Exception) {
                // The type only: a provider's message can carry the file's path.
                Log.w("PlaylistPicker", "import failed: ${e.javaClass.simpleName}")
                main.post { request.result.error("read_failed", null, null) }
            }
        }
    }

    /** Answers a caller still waiting when the Activity goes away. */
    fun cancel() {
        pending?.result?.success(null)
        pending = null
    }

    private fun displayName(uri: Uri): String {
        val queried = try {
            activity.contentResolver
                .query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
        } catch (e: Exception) {
            null
        }
        return queried ?: uri.lastPathSegment ?: ""
    }

    companion object {
        const val REQUEST_CODE = 4122
    }
}
