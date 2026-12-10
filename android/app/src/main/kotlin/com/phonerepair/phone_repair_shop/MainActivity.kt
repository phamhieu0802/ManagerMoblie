package com.phonerepair.phone_repair_shop

import android.app.Activity
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private var pendingSave: PendingSave? = null

    private class PendingSave(
        val bytes: ByteArray?,
        val sourcePath: String?,
        val fileName: String,
        val result: MethodChannel.Result
    )

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL
        ).setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "savePdf" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName") ?: "S1A.pdf"
                    if (bytes == null && sourcePath == null) {
                        result.error("bad_args", "bytes and sourcePath are null", null)
                    } else {
                        launchCreateDocument(bytes, sourcePath, fileName, "application/pdf", result)
                    }
                }
                "saveFile" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val sourcePath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName") ?: "backup.json"
                    val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                    if (bytes == null && sourcePath == null) {
                        result.error("bad_args", "bytes and sourcePath are null", null)
                    } else {
                        launchCreateDocument(bytes, sourcePath, fileName, mimeType, result)
                    }
                }
                else -> result.notImplemented()
            }
        }

        setupFcmGuardChannel(flutterEngine)
    }

    // ─────────────────────────────────────────────────────────────
    // FCM Guard: giữ app sống để nhận thông báo trên Honor MagicOS...
    // ─────────────────────────────────────────────────────────────
    private fun setupFcmGuardChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            FCM_GUARD_CHANNEL
        ).setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "getStatus" -> result.success(buildGuardStatus())
                "setGuardEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    if (enabled) startGuardService() else stopGuardService()
                    result.success(true)
                }
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(true)
                }
                "openAutostartSettings" -> result.success(openAutostartSettings())
                "openNotificationSettings" -> {
                    openNotificationSettings()
                    result.success(true)
                }
                "openBatteryOptimizationSettings" -> {
                    openBatteryOptimizationSettings()
                    result.success(true)
                }
                "openAppDetails" -> {
                    openAppDetails()
                    result.success(true)
                }
                "openIntelligentPowerSettings" -> result.success(openIntelligentPowerSettings())
                else -> result.notImplemented()
            }
        }
    }

    private fun buildGuardStatus(): Map<String, Any?> {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notificationsEnabled = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            nm.areNotificationsEnabled()
        } else {
            true
        }
        return mapOf(
            "sdkInt" to Build.VERSION.SDK_INT,
            "manufacturer" to Build.MANUFACTURER,
            "brand" to Build.BRAND,
            "model" to Build.MODEL,
            "isHonor" to isHonorDevice(),
            "ignoringBatteryOptimizations" to power.isIgnoringBatteryOptimizations(packageName),
            "serviceRunning" to isGuardServiceRunning(),
            "guardEnabled" to FcmGuardPrefs.isEnabled(this),
            "notificationsEnabled" to notificationsEnabled,
            "autostartSettingsAvailable" to (resolveAutostartComponent() != null)
        )
    }

    private fun isHonorDevice(): Boolean {
        val m = Build.MANUFACTURER.lowercase()
        val b = Build.BRAND.lowercase()
        return m.contains("honor") || b.contains("honor") ||
            m.contains("huawei") || b.contains("huawei")
    }

    private fun startGuardService() {
        FcmGuardPrefs.setEnabled(this, true)
        val intent = Intent(this, FcmGuardService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    private fun stopGuardService() {
        FcmGuardPrefs.setEnabled(this, false)
        stopService(Intent(this, FcmGuardService::class.java))
    }

    @Suppress("DEPRECATION")
    private fun isGuardServiceRunning(): Boolean {
        return try {
            val am = getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            am.getRunningServices(Int.MAX_VALUE).any {
                it.service.className == FcmGuardService::class.java.name
            }
        } catch (_: Exception) {
            FcmGuardPrefs.isEnabled(this)
        }
    }

    private fun requestIgnoreBatteryOptimizations() {
        try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
        } catch (_: Exception) {
            openBatteryOptimizationSettings()
        }
    }

    private fun openBatteryOptimizationSettings() {
        try {
            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        } catch (_: Exception) {
            openAppDetails()
        }
    }

    private fun openNotificationSettings() {
        try {
            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            }
            startActivity(intent)
        } catch (_: Exception) {
            openAppDetails()
        }
    }

    private fun openAppDetails() {
        try {
            val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
        } catch (_: Exception) {
            // Không mở được — bỏ qua.
        }
    }

    /** Mở trang "Khởi động thông minh" của app trong trình quản lý hệ thống. */
    private fun openIntelligentPowerSettings(): Boolean {
        val component = resolveAutostartComponent() ?: return false
        return try {
            val intent = Intent().apply {
                this.component = component
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun openAutostartSettings(): Boolean {
        if (openIntelligentPowerSettings()) return true
        openAppDetails()
        return false
    }

    private fun resolveAutostartComponent(): ComponentName? {
        for (component in AUTOSTART_COMPONENTS) {
            val intent = Intent().setComponent(component)
            if (packageManager.resolveActivity(intent, 0) != null) {
                return component
            }
        }
        return null
    }

    private fun launchCreateDocument(
        bytes: ByteArray?,
        sourcePath: String?,
        fileName: String,
        mimeType: String,
        result: MethodChannel.Result
    ) {
        pendingSave = PendingSave(bytes, sourcePath, fileName, result)
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType
            putExtra(Intent.EXTRA_TITLE, fileName)
        }
        try {
            startActivityForResult(intent, REQ_CREATE_DOC)
        } catch (e: Exception) {
            pendingSave = null
            result.error("open_failed", "Không thể mở bảng chọn lưu: $e", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CREATE_DOC) return
        val pending = pendingSave ?: return
        pendingSave = null
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            pending.result.success(null)
            return
        }
        val uri: Uri = data.data!!
        try {
            contentResolver.openOutputStream(uri)?.use { out ->
                if (pending.sourcePath != null) {
                    java.io.FileInputStream(java.io.File(pending.sourcePath)).use { input ->
                        input.copyTo(out)
                    }
                } else if (pending.bytes != null) {
                    out.write(pending.bytes)
                }
            } ?: run {
                pending.result.error("write_failed", "Không thể mở file để ghi.", null)
                return
            }
            val displayName = queryDisplayName(uri) ?: pending.fileName
            pending.result.success(displayName)
        } catch (e: Exception) {
            pending.result.error("write_failed", "Lưu file thất bại: $e", null)
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        private const val CHANNEL = "com.phonerepair.phone_repair_shop/save_file"
        private const val FCM_GUARD_CHANNEL = "com.phonerepair.phone_repair_shop/fcm_guard"
        private const val REQ_CREATE_DOC = 0x5A1

        /** Các trang "Khởi động" / "Tự khởi động" của từng hãng (thử lần lượt). */
        private val AUTOSTART_COMPONENTS = listOf(
            // Honor / Huawei (MagicOS, EMUI)
            ComponentName(
                "com.hihonor.systemmanager",
                "com.hihonor.systemmanager.startupmanager.StartupAppActivity"
            ),
            ComponentName(
                "com.hihonor.systemmanager",
                "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"
            ),
            ComponentName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"
            ),
            ComponentName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity"
            ),
            // Xiaomi (MIUI / HyperOS)
            ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart.AutoStartManagementActivity"
            ),
            // Oppo / Realme
            ComponentName(
                "com.coloros.safecenter",
                "com.coloros.safecenter.permission.startup.StartupAppListActivity"
            ),
            ComponentName(
                "com.coloros.safecenter",
                "com.coloros.safecenter.startupapp.StartupAppListActivity"
            ),
            ComponentName(
                "com.oppo.safe",
                "com.oppo.safe.permission.startup.StartupAppListActivity"
            ),
            // Vivo / iQoo
            ComponentName(
                "com.vivo.permissionmanager",
                "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"
            ),
            ComponentName(
                "com.iqoo.secure",
                "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"
            ),
            // Asus
            ComponentName(
                "com.asus.mobilemanager",
                "com.asus.mobilemanager.autostart.AutoStartManagementActivity"
            ),
            ComponentName(
                "com.asus.mobilemanager",
                "com.asus.mobilemanager.powersaver.PowerSaverSettings"
            ),
            // Letv
            ComponentName(
                "com.letv.android.letvsafe",
                "com.letv.android.letvsafe.AutobootManageActivity"
            )
        )
    }
}
