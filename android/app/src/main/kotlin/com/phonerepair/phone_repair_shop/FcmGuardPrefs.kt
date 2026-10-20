package com.phonerepair.phone_repair_shop

import android.content.Context

/**
 * Lưu trạng thái bật/tắt FCM Guard vào SharedPreferences của tiến trình native.
 *
 * Phải lưu ở phía native (không dùng Flutter shared_preferences) để
 * [BootReceiver] đọc được ngay khi máy khởi động, trước khi Flutter engine chạy.
 */
object FcmGuardPrefs {
    private const val PREFS_NAME = "fcm_guard_prefs"
    private const val KEY_ENABLED = "guard_enabled"

    fun isEnabled(context: Context): Boolean =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_ENABLED, false)

    fun setEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_ENABLED, enabled)
            .apply()
    }
}
