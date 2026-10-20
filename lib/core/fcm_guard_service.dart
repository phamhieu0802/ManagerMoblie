import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Trạng thái chẩn đoán thông báo, lấy từ tiến trình native Android.
class FcmGuardStatus {
  final int sdkInt;
  final String manufacturer;
  final String brand;
  final String model;
  final bool isHonor;
  final bool ignoringBatteryOptimizations;
  final bool serviceRunning;
  final bool guardEnabled;
  final bool notificationsEnabled;
  final bool autostartSettingsAvailable;

  const FcmGuardStatus({
    required this.sdkInt,
    required this.manufacturer,
    required this.brand,
    required this.model,
    required this.isHonor,
    required this.ignoringBatteryOptimizations,
    required this.serviceRunning,
    required this.guardEnabled,
    required this.notificationsEnabled,
    required this.autostartSettingsAvailable,
  });

  factory FcmGuardStatus.fromMap(Map<dynamic, dynamic> m) {
    return FcmGuardStatus(
      sdkInt: (m['sdkInt'] as num?)?.toInt() ?? 0,
      manufacturer: m['manufacturer'] as String? ?? '',
      brand: m['brand'] as String? ?? '',
      model: m['model'] as String? ?? '',
      isHonor: m['isHonor'] as bool? ?? false,
      ignoringBatteryOptimizations:
          m['ignoringBatteryOptimizations'] as bool? ?? false,
      serviceRunning: m['serviceRunning'] as bool? ?? false,
      guardEnabled: m['guardEnabled'] as bool? ?? false,
      notificationsEnabled: m['notificationsEnabled'] as bool? ?? true,
      autostartSettingsAvailable:
          m['autostartSettingsAvailable'] as bool? ?? false,
    );
  }

  /// Các hãng có cơ chế tiết kiệm pin / kill app nền "hung hãn".
  bool get isAggressiveOem {
    final m = manufacturer.toLowerCase();
    final b = brand.toLowerCase();
    const keys = [
      'honor', 'huawei', 'xiaomi', 'redmi', 'poco', 'oppo', 'realme',
      'vivo', 'iqoo', 'oneplus', 'asus', 'letv', 'meizu', 'tecno', 'infinix',
    ];
    return keys.any((k) => m.contains(k) || b.contains(k));
  }

  String get deviceLabel {
    final parts = [manufacturer, model].where((e) => e.trim().isNotEmpty);
    return parts.join(' ');
  }
}

/// Cầu nối tới kênh native `fcm_guard` trong MainActivity.
///
/// Trên Windows / web mọi thao tác trả về no-op để app không vỡ.
class FcmGuardService {
  FcmGuardService._();

  static const _channel =
      MethodChannel('com.phonerepair.phone_repair_shop/fcm_guard');

  /// FCM Guard chỉ có ý nghĩa trên Android.
  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  /// Đọc trạng thái chẩn đoán hiện tại. Trả null nếu không phải Android.
  static Future<FcmGuardStatus?> status() async {
    if (!isSupported) return null;
    try {
      final map = await _channel.invokeMethod<Map<dynamic, dynamic>>('getStatus');
      if (map == null) return null;
      return FcmGuardStatus.fromMap(map);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Bật/tắt foreground service giữ kết nối thông báo.
  static Future<bool> setGuardEnabled(bool enabled) async {
    if (!isSupported) return false;
    try {
      await _channel.invokeMethod('setGuardEnabled', {'enabled': enabled});
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Nếu đã từng bật nhưng service chưa chạy (máy vừa khởi động lại / app bị
  /// force-stop), khởi động lại guard.
  static Future<void> ensureRunning() async {
    if (!isSupported) return;
    final s = await status();
    if (s == null) return;
    if (s.guardEnabled && !s.serviceRunning) {
      await setGuardEnabled(true);
    }
  }

  /// Xin miễn tối ưu pin (mở hộp thoại hệ thống).
  static Future<void> requestIgnoreBatteryOptimizations() async {
    if (!isSupported) return;
    await _invoke('requestIgnoreBatteryOptimizations');
  }

  /// Mở trang "Tự khởi động" của hãng. Trả true nếu mở được trang chuyên dụng
  /// (ngược lại đã mở trang chi tiết ứng dụng).
  static Future<bool> openAutostartSettings() async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openAutostartSettings');
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> openNotificationSettings() async {
    if (!isSupported) return;
    await _invoke('openNotificationSettings');
  }

  static Future<void> openBatteryOptimizationSettings() async {
    if (!isSupported) return;
    await _invoke('openBatteryOptimizationSettings');
  }

  static Future<void> openAppDetails() async {
    if (!isSupported) return;
    await _invoke('openAppDetails');
  }

  static Future<void> _invoke(String method) async {
    try {
      await _channel.invokeMethod(method);
    } catch (_) {
      // Mở được hay không phụ thuộc ROM — bỏ qua lỗi để không làm vỡ UI.
    }
  }
}
