import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart' as ph;

import '../../../core/app_toast.dart';
import '../../../core/fcm_guard_service.dart';
import '../../../core/firebase_service.dart';

/// Màn hình "Trợ lý thông báo" (FCM Guard).
///
/// Kiểm tra và hướng dẫn người dùng khắc phục tình trạng hệ điều hành tự động
/// kill app khiến không nhận được thông báo — đặc biệt trên Honor MagicOS,
/// Xiaomi, Oppo, Vivo...
class FcmGuardScreen extends StatefulWidget {
  const FcmGuardScreen({super.key});

  @override
  State<FcmGuardScreen> createState() => _FcmGuardScreenState();
}

class _FcmGuardScreenState extends State<FcmGuardScreen>
    with WidgetsBindingObserver {
  bool _loading = true;
  bool _busy = false;
  FcmGuardStatus? _status;
  bool _notifGranted = true;
  String? _token;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _reload();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Khi quay lại từ màn hình cài đặt hệ thống, cập nhật lại chẩn đoán.
    if (state == AppLifecycleState.resumed) _reload();
  }

  Future<void> _reload() async {
    final status = await FcmGuardService.status();
    bool notifGranted = true;
    String? token;
    try {
      final perm = await ph.Permission.notification.status;
      notifGranted = perm.isGranted;
    } catch (_) {
      notifGranted = status?.notificationsEnabled ?? true;
    }
    try {
      token = await FirebaseMessaging.instance.getToken();
    } catch (_) {
      token = null;
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      _notifGranted = notifGranted;
      _token = token;
      _loading = false;
    });
  }

  Future<void> _toggleGuard(bool enabled) async {
    setState(() => _busy = true);
    final ok = await FcmGuardService.setGuardEnabled(enabled);
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      showToast(context, 'Không cập nhật được FCM Guard trên thiết bị này.',
          error: true);
      return;
    }
    showToast(context,
        enabled ? 'Đã bật bảo vệ thông báo.' : 'Đã tắt bảo vệ thông báo.');
    _reload();
  }

  Future<void> _requestNotification() async {
    final status = await ph.Permission.notification.request();
    if (!mounted) return;
    setState(() => _notifGranted = status.isGranted);
    if (!status.isGranted) {
      showToast(context, 'Bạn cần cho phép thông báo trong Cài đặt.', error: true);
    }
    _reload();
  }

  Future<void> _requestBattery() async {
    await FcmGuardService.requestIgnoreBatteryOptimizations();
  }

  Future<void> _openAutostart() async {
    final ok = await FcmGuardService.openAutostartSettings();
    if (!mounted) return;
    if (!ok) {
      showToast(context,
          'Hãy bật "Tự khởi động / Khởi động thông minh" cho app trong Cài đặt.');
    }
  }

  Future<void> _testNotification() async {
    await FirebaseService.showTestNotification();
    if (!mounted) return;
    showToast(context, 'Đã gửi thông báo thử. Hãy kiểm tra thanh thông báo.');
  }

  @override
  Widget build(BuildContext context) {
    final supported = FcmGuardService.isSupported;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Trợ lý thông báo'),
        actions: [
          IconButton(
            tooltip: 'Kiểm tra lại',
            onPressed: _loading ? null : _reload,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: !supported
            ? const _UnsupportedNote()
            : _loading
                ? const Center(child: CircularProgressIndicator())
                : RefreshIndicator(
                    onRefresh: _reload,
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                      children: [
                        _Header(status: _status),
                        const SizedBox(height: 12),
                        _CheckTile(
                          icon: Icons.notifications_active_outlined,
                          title: 'Quyền hiển thị thông báo',
                          subtitle: _notifGranted
                              ? 'Đã được phép hiển thị thông báo.'
                              : 'Ứng dụng chưa được phép hiển thị thông báo.',
                          state: _notifGranted ? _CheckState.ok : _CheckState.error,
                          actionLabel: _notifGranted ? null : 'Cho phép',
                          onAction: _notifGranted ? null : _requestNotification,
                        ),
                        _CheckTile(
                          icon: Icons.battery_saver_outlined,
                          title: 'Tối ưu pin',
                          subtitle: (_status?.ignoringBatteryOptimizations ?? false)
                              ? 'Đã tắt tối ưu pin cho ứng dụng.'
                              : 'Hệ thống có thể tạm dừng app để tiết kiệm pin. Hãy chọn "Không tối ưu".',
                          state: (_status?.ignoringBatteryOptimizations ?? false)
                              ? _CheckState.ok
                              : _CheckState.warning,
                          actionLabel: (_status?.ignoringBatteryOptimizations ?? false)
                              ? null
                              : 'Tắt tối ưu',
                          onAction: (_status?.ignoringBatteryOptimizations ?? false)
                              ? null
                              : _requestBattery,
                        ),
                        _CheckTile(
                          icon: Icons.rocket_launch_outlined,
                          title: 'Tự khởi động',
                          subtitle: (_status?.autostartSettingsAvailable ?? false)
                              ? 'Bật "Khởi động thông minh" để app tự chạy lại. Nhấn để mở cài đặt.'
                              : 'Một số máy cần bật thủ công "Tự khởi động" cho ứng dụng.',
                          state: _CheckState.warning,
                          actionLabel: 'Mở cài đặt',
                          onAction: _openAutostart,
                        ),
                        _CheckTile(
                          icon: Icons.security_outlined,
                          title: 'Bảo vệ thông báo (FCM Guard)',
                          subtitle: (_status?.serviceRunning ?? false)
                              ? 'Đang chạy nền để giữ kết nối nhận thông báo.'
                              : 'Chưa bật. Bật để hệ thống khó đóng ứng dụng khi chạy nền.',
                          state: (_status?.serviceRunning ?? false)
                              ? _CheckState.ok
                              : _CheckState.off,
                          trailing: Switch(
                            value: _busy
                                ? (_status?.guardEnabled ?? false)
                                : (_status?.serviceRunning ?? false),
                            onChanged: _busy ? null : _toggleGuard,
                          ),
                        ),
                        const SizedBox(height: 8),
                        _TestCard(onTest: _testNotification),
                        if (_status?.isHonor ?? false) ...[
                          const SizedBox(height: 12),
                          const _HonorGuide(),
                        ],
                        const SizedBox(height: 12),
                        _DeviceCard(status: _status, token: _token),
                      ],
                    ),
                  ),
      ),
    );
  }
}

// ──────────────────────────────────────────────
// UI helpers
// ──────────────────────────────────────────────
enum _CheckState { ok, warning, error, off }

class _Header extends StatelessWidget {
  final FcmGuardStatus? status;
  const _Header({required this.status});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF1D4ED8), Color(0xFF3B82F6)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          const Icon(Icons.health_and_safety_outlined,
              color: Colors.white, size: 40),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Trợ lý nhận thông báo',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                Text(
                  (status?.isAggressiveOem ?? false)
                      ? 'Thiết bị của bạn có cơ chế tiết kiệm pin mạnh. Hãy làm theo các bước bên dưới để không bỏ lỡ thông báo.'
                      : 'Hoàn tất các mục bên dưới để đảm bảo app luôn nhận được thông báo.',
                  style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.92),
                      fontSize: 12.5,
                      height: 1.35),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CheckTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final _CheckState state;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Widget? trailing;

  const _CheckTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.state,
    this.actionLabel,
    this.onAction,
    this.trailing,
  });

  Color get _color => switch (state) {
        _CheckState.ok => const Color(0xFF16A34A),
        _CheckState.warning => const Color(0xFFD97706),
        _CheckState.error => const Color(0xFFDC2626),
        _CheckState.off => const Color(0xFF6B7280),
      };

  IconData get _stateIcon => switch (state) {
        _CheckState.ok => Icons.check_circle,
        _CheckState.warning => Icons.warning_amber_rounded,
        _CheckState.error => Icons.error,
        _CheckState.off => Icons.radio_button_unchecked,
      };

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.grey.shade300),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: const Color(0xFF1D4ED8), size: 24),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(title,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700, fontSize: 14)),
                      ),
                      if (trailing == null)
                        Icon(_stateIcon, color: _color, size: 20),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(subtitle,
                      style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.grey.shade700,
                          height: 1.35)),
                  if (actionLabel != null) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 32,
                      child: OutlinedButton(
                        onPressed: onAction,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          side: BorderSide(color: _color),
                          foregroundColor: _color,
                          textStyle: const TextStyle(
                              fontSize: 12.5, fontWeight: FontWeight.w700),
                        ),
                        child: Text(actionLabel!),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ],
          ],
        ),
      ),
    );
  }
}

class _TestCard extends StatelessWidget {
  final VoidCallback onTest;
  const _TestCard({required this.onTest});

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: onTest,
      icon: const Icon(Icons.send_outlined),
      label: const Text('Gửi thông báo thử'),
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(46),
      ),
    );
  }
}

class _HonorGuide extends StatelessWidget {
  const _HonorGuide();

  @override
  Widget build(BuildContext context) {
    const steps = [
      'Mở Cài đặt → Ứng dụng → Khởi động thông minh (hoặc "Quản lý khởi động").',
      'Tìm "Manager MSR" và bật cả 3 mục: Tự khởi động, Khởi động phụ, Chạy nền.',
      'Vào Cài đặt → Pin → Khởi động ứng dụng → chọn "Quản lý thủ công".',
      'Trong Đa nhiệm gần đây, vuốt xuống khóa ứng dụng để hệ thống không tự đóng.',
    ];
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.grey.shade300),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.phone_android, size: 20, color: Color(0xFF1D4ED8)),
                SizedBox(width: 8),
                Text('Hướng dẫn cho Honor / MagicOS',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
              ],
            ),
            const SizedBox(height: 10),
            for (var i = 0; i < steps.length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CircleAvatar(
                      radius: 10,
                      backgroundColor: const Color(0xFF1D4ED8),
                      child: Text('${i + 1}',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.w800)),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(steps[i],
                          style: TextStyle(
                              fontSize: 12.5,
                              color: Colors.grey.shade800,
                              height: 1.35)),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  final FcmGuardStatus? status;
  final String? token;
  const _DeviceCard({required this.status, required this.token});

  @override
  Widget build(BuildContext context) {
    final masked = token == null
        ? 'Chưa lấy được (kiểm tra mạng)'
        : token!.length > 16
            ? '${token!.substring(0, 8)}…${token!.substring(token!.length - 6)}'
            : token!;
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.grey.shade300),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Thông tin thiết bị',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
            const SizedBox(height: 8),
            _kv('Thiết bị', status?.deviceLabel ?? '—'),
            _kv('Android', 'API ${status?.sdkInt ?? '—'}'),
            _kv('FCM token', masked),
          ],
        ),
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 92,
              child: Text(k,
                  style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600)),
            ),
            Expanded(
              child: Text(v,
                  style: const TextStyle(
                      fontSize: 12.5, fontWeight: FontWeight.w600)),
            ),
          ],
        ),
      );
}

class _UnsupportedNote extends StatelessWidget {
  const _UnsupportedNote();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(24),
        child: Text(
          'Tính năng bảo vệ thông báo chỉ áp dụng cho thiết bị Android.',
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}
