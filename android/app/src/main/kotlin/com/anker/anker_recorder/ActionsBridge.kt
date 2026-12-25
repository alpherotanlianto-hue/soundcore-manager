package com.anker.anker_recorder

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.TimeZone

/** To-do notification, and sending text straight to an AI app. */
class ActionsBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "com.anker.anker_recorder/actions")
    private val notifications =
        activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private var openPending = false

    init {
        channel.setMethodCallHandler(::handle)
    }

    /** Remembers a tap on the notification until Dart asks for it. */
    fun onIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(EXTRA_OPEN, false) != true) return
        // Otherwise recreating the activity would open the list again.
        intent.removeExtra(EXTRA_OPEN)
        // Reopening from Recents replays the original intent.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        openPending = true
        channel.invokeMethod("open", null)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "consumeOpen" -> {
                result.success(openPending)
                openPending = false
            }
            "notify" -> {
                notify(call.argument<String>("title")!!, call.argument<String>("body")!!)
                result.success(null)
            }
            "cancel" -> {
                notifications.cancel(NOTIFICATION_ID)
                result.success(null)
            }
            "timeZone" -> result.success(TimeZone.getDefault().id)
            "shareTargets" -> result.success(shareTargets())
            "sendText" -> result.success(
                sendText(call.argument<String>("package")!!, call.argument<String>("text")!!),
            )
            else -> result.notImplemented()
        }
    }

    private fun notify(title: String, body: String) {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            notifications.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "To-dos found",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ),
            )
            Notification.Builder(activity, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(activity)
        }
        val open = Intent(activity, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(EXTRA_OPEN, true)
        notifications.notify(
            NOTIFICATION_ID,
            builder
                .setSmallIcon(R.drawable.ic_sync_notification)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setAutoCancel(true)
                .setContentIntent(
                    PendingIntent.getActivity(
                        activity,
                        NOTIFICATION_ID,
                        open,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    ),
                )
                .build(),
        )
    }

    private fun sendIntent(packageName: String) =
        Intent(Intent.ACTION_SEND).setType("text/plain").setPackage(packageName)

    private fun shareTargets(): List<Map<String, Any>> {
        val manager = activity.packageManager
        return AI_PACKAGES.mapNotNull { name ->
            @Suppress("DEPRECATION")
            val match = manager.queryIntentActivities(sendIntent(name), 0).firstOrNull()
                ?: return@mapNotNull null
            val app = match.activityInfo.applicationInfo
            mapOf(
                "package" to name,
                "name" to manager.getApplicationLabel(app).toString(),
                "icon" to png(manager.getApplicationIcon(app)),
            )
        }
    }

    private fun png(icon: Drawable): ByteArray {
        val bitmap = Bitmap.createBitmap(ICON_SIZE, ICON_SIZE, Bitmap.Config.ARGB_8888)
        icon.setBounds(0, 0, ICON_SIZE, ICON_SIZE)
        icon.draw(Canvas(bitmap))
        return ByteArrayOutputStream().use {
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)
            it.toByteArray()
        }
    }

    private fun sendText(packageName: String, text: String): Boolean = try {
        activity.startActivity(sendIntent(packageName).putExtra(Intent.EXTRA_TEXT, text))
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }

    companion object {
        private const val CHANNEL_ID = "actions_found"
        private const val NOTIFICATION_ID = 3201
        private const val EXTRA_OPEN = "com.anker.anker_recorder.OPEN_ACTIONS"
        private const val ICON_SIZE = 96

        // Each one also needs a <package> entry under <queries> in the manifest.
        private val AI_PACKAGES = listOf(
            "com.anthropic.claude",
            "com.google.android.apps.bard",
            "com.facebook.aura",
            "com.openai.chatgpt",
        )
    }
}
