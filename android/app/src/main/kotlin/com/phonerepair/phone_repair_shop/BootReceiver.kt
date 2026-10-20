package com.phonerepair.phone_repair_shop

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * Khởi động lại [FcmGuardService] sau khi máy khởi động hoặc app được cập nhật,
 * nếu người dùng đã bật FCM Guard trước đó.
 */
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val accepted = action == Intent.ACTION_BOOT_COMPLETED ||
            action == "android.intent.action.QUICKBOOT_POWERON" ||
            action == "com.htc.intent.action.QUICKBOOT_POWERON" ||
            action == Intent.ACTION_MY_PACKAGE_REPLACED
        if (!accepted) return
        if (!FcmGuardPrefs.isEnabled(context)) return

        val serviceIntent = Intent(context, FcmGuardService::class.java)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        } catch (_: Exception) {
            // Một số ROM chặn start FGS lúc boot — người dùng mở app sẽ bật lại.
        }
    }
}
