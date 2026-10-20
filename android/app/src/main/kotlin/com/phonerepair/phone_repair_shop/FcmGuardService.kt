package com.phonerepair.phone_repair_shop

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Foreground service giữ tiến trình ứng dụng luôn sống để kết nối Firebase
 * Cloud Messaging không bị hệ điều hành dọn.
 *
 * Trên các máy Android tùy biến (Honor/Huawei MagicOS, Xiaomi, Oppo, Vivo...),
 * hệ thống thường "đóng băng" hoặc kill app nền sau vài phút, khiến app không
 * nhận được thông báo. Một foreground service kèm thông báo thường trực giúp
 * tiến trình không bị dọn.
 */
class FcmGuardService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            FcmGuardPrefs.setEnabled(this, false)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
            stopSelf()
            return START_NOT_STICKY
        }

        startAsForeground()
        // Đánh dấu đang bật để BootReceiver tự khởi động lại sau khi reboot.
        FcmGuardPrefs.setEnabled(this, true)
        // START_STICKY: hệ thống tự dựng lại service nếu bị kill.
        return START_STICKY
    }

    private fun startAsForeground() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun buildNotification(): Notification {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        var contentPI: PendingIntent? = null
        if (launchIntent != null) {
            contentPI = PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                pendingIntentFlags()
            )
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        builder
            .setContentTitle("Đang bảo vệ thông báo")
            .setContentText("Ứng dụng đang chạy nền để nhận thông báo đơn sửa chữa.")
            .setSmallIcon(R.drawable.ic_stat_notify)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)

        if (contentPI != null) builder.setContentIntent(contentPI)

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            @Suppress("DEPRECATION")
            builder.setPriority(Notification.PRIORITY_MIN)
        }

        return builder.build()
    }

    private fun pendingIntentFlags(): Int {
        val immutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_IMMUTABLE
        } else {
            0
        }
        return PendingIntent.FLAG_UPDATE_CURRENT or immutable
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Bảo vệ thông báo (FCM Guard)",
            NotificationManager.IMPORTANCE_MIN
        ).apply {
            description = "Duy trì kết nối để nhận thông báo khi app bị hệ thống dọn nền."
            setShowBadge(false)
            enableLights(false)
            enableVibration(false)
        }
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.createNotificationChannel(channel)
    }

    companion object {
        const val ACTION_STOP = "com.phonerepair.phone_repair_shop.FCM_GUARD_STOP"
        private const val CHANNEL_ID = "fcm_guard_channel"
        private const val NOTIFICATION_ID = 0x5A2
    }
}
