package com.example.local_ai_app

import android.app.Activity
import android.content.Intent
import android.provider.DocumentsContract
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

internal class LearningBackup(private val activity: Activity) : MethodChannel.MethodCallHandler {
    private companion object {
        const val CREATE_BACKUP = 9022
    }

    private data class Export(
        val manifest: String,
        val files: Map<String, String>,
        val result: MethodChannel.Result
    )

    private var pending: Export? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "save") {
            result.notImplemented()
            return
        }
        if (pending != null) {
            result.error("backup_busy", "A backup is already in progress.", null)
            return
        }
        val name = call.argument<String>("name")
        val manifest = call.argument<String>("manifest")
        val files = call.argument<Map<String, String>>("files")
        if (name == null || manifest == null || files == null) {
            result.error("backup_arguments", "Missing backup data.", null)
            return
        }
        pending = Export(manifest, files, result)
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/zip"
            putExtra(Intent.EXTRA_TITLE, name)
        }
        try {
            activity.startActivityForResult(intent, CREATE_BACKUP)
        } catch (error: Exception) {
            pending = null
            result.error("backup_picker", error.message, null)
        }
    }

    fun handleActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != CREATE_BACKUP) return false
        val export = pending ?: return true
        val destination = data?.data
        if (resultCode != Activity.RESULT_OK || destination == null) {
            pending = null
            export.result.success(false)
            return true
        }

        val resolver = activity.contentResolver
        Thread {
            val failure = runCatching {
                val output = resolver.openOutputStream(destination, "wt")
                    ?: throw IOException("Could not open the selected file.")
                ZipOutputStream(output.buffered()).use { zip ->
                    zip.setLevel(Deflater.NO_COMPRESSION)
                    zip.putNextEntry(ZipEntry("learning-data.json"))
                    zip.write(export.manifest.toByteArray(Charsets.UTF_8))
                    zip.closeEntry()
                    for ((entry, path) in export.files) {
                        zip.putNextEntry(ZipEntry(entry))
                        File(path).inputStream().use { it.copyTo(zip) }
                        zip.closeEntry()
                    }
                }
            }.exceptionOrNull()
            if (failure != null) {
                runCatching { DocumentsContract.deleteDocument(resolver, destination) }
            }
            activity.runOnUiThread {
                pending = null
                if (failure == null) {
                    export.result.success(true)
                } else {
                    export.result.error("backup_write", failure.message, null)
                }
            }
        }.start()
        return true
    }
}
