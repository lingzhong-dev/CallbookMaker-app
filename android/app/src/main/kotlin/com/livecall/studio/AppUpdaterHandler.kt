package com.livecall.studio

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Launches the Android system package installer for a downloaded APK via
 * [UpdateFileProvider], prompting for unknown-sources install permission on
 * Android 8.0+ when not yet granted.
 */
object AppUpdaterHandler {
    private const val CHANNEL_NAME = "com.livecall.studio/app_updater"
    private const val APK_MIME_TYPE = "application/vnd.android.package-archive"

    fun register(flutterEngine: FlutterEngine, context: Context) {
        val appContext = context.applicationContext
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
            .setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
                if (call.method != "installApk") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val filePath = call.argument<String>("filePath")?.trim()
                if (filePath.isNullOrEmpty()) {
                    result.error("INVALID_ARGS", "filePath must not be empty", null)
                    return@setMethodCallHandler
                }
                val apkFile = File(filePath)
                if (!apkFile.exists() || !apkFile.isFile) {
                    result.error("FILE_NOT_FOUND", "APK file not found: $filePath", null)
                    return@setMethodCallHandler
                }
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !appContext.packageManager.canRequestPackageInstalls()
                    ) {
                        val settingsIntent = Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:${appContext.packageName}"),
                        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        appContext.startActivity(settingsIntent)
                        result.success("permission_required")
                        return@setMethodCallHandler
                    }

                    val authority = "${appContext.packageName}.update_fileprovider"
                    val contentUri = FileProvider.getUriForFile(appContext, authority, apkFile)
                    val installIntent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(contentUri, APK_MIME_TYPE)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    appContext.startActivity(installIntent)
                    result.success("launched")
                } catch (err: ActivityNotFoundException) {
                    result.error(
                        "INSTALLER_NOT_FOUND",
                        err.message ?: "No system installer activity found",
                        null,
                    )
                } catch (err: Exception) {
                    result.error(
                        "INSTALL_FAILED",
                        err.message ?: err.toString(),
                        null,
                    )
                }
            }
    }
}
