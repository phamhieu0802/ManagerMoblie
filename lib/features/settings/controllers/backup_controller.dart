import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/app_logger.dart';
import '../../../core/supabase_service.dart';
import '../screens/app_info_screen.dart' show kAppVersion;

const String kBackupFormat = 'repair_shop_backup';
const int kBackupVersion = 1;
const int kMaxCloudBackups = 7;
const String kBackupBucket = 'backups';
const Duration kAutoBackupInterval = Duration(hours: 24);

class BackupException implements Exception {
  final String message;
  const BackupException(this.message);
  @override
  String toString() => message;
}

class CloudBackupInfo {
  final String fileName;
  final DateTime? createdAt;
  const CloudBackupInfo({required this.fileName, this.createdAt});
}

/// Xuất/nhập dữ liệu dự phòng:
/// - Xuất toàn bộ dữ liệu của cửa hàng ra file JSON (lưu máy) hoặc đẩy lên
///   Supabase Storage bucket "backups".
/// - Khôi phục qua RPC `restore_store_data` (security definer, chạy atomic
///   trong 1 transaction — lỗi giữa chừng thì hoàn tác toàn bộ). Nếu dữ liệu
///   quá lớn khiến RPC vượt timeout/payload limit, tự động chuyển sang khôi phục
///   theo từng lô (batch) sau khi dọn sạch dữ liệu cũ.
class BackupController {
  static const List<String> _businessTables = [
    'customers',
    'part_categories',
    'repair_orders',
    'repair_order_status_history',
    'inventory_parts',
    'inventory_transactions',
    'stock_counts',
    'cash_accounts',
    'debts',
    'debt_transactions',
    'transactions',
    'salary_payments',
    'qr_codes',
    'notifications',
    'employee_invites',
    'profiles',
  ];

  /// Thứ tự chèn bảng thỏa mãn ràng buộc khóa ngoại khi khôi phục theo lô.
  static const List<String> _restoreTableOrder = [
    'part_categories',
    'customers',
    'cash_accounts',
    'debts',
    'repair_orders',
    'repair_order_status_history',
    'inventory_parts',
    'inventory_transactions',
    'stock_counts',
    'debt_transactions',
    'transactions',
    'salary_payments',
    'qr_codes',
    'notifications',
    'employee_invites',
  ];

  static const int _insertBatchSize = 300;
  static const MethodChannel _saveFileChannel =
      MethodChannel('com.phonerepair.phone_repair_shop/save_file');

  static Future<Map<String, dynamic>> buildPayload({
    required String storeId,
    required String storeCode,
    required String storeName,
  }) async {
    final data = <String, List<Map<String, dynamic>>>{};
    for (final table in _businessTables) {
      try {
        if (table == 'repair_order_status_history') {
          final orderIds = (data['repair_orders'] ?? const [])
              .map((r) => r['id'])
              .whereType<String>()
              .toSet();
          if (orderIds.isEmpty) {
            data[table] = [];
            continue;
          }
          // RLS của repair_order_status_history đã giới hạn theo cửa hàng qua
          // repair_orders. Lấy thẳng toàn bộ các trang (order theo id) rồi lọc
          // theo orderIds để tránh hàng trăm request inFilter tuần tự khi >1000 đơn.
          final allRows = await SupabaseService.fetchAllPages((from, to) {
            return SupabaseService.client
                .from(table)
                .select()
                .order('id', ascending: true)
                .range(from, to);
          });
          data[table] = allRows
              .where((r) => orderIds.contains(r['repair_order_id']))
              .toList();
          continue;
        }
        final rows = await SupabaseService.fetchAllPages((from, to) {
          return SupabaseService.client
              .from(table)
              .select()
              .eq('store_id', storeId)
              .order('id', ascending: true)
              .range(from, to);
        });
        var stored = rows;
        if (table == 'transactions') {
          stored = stored.map((r) {
            if (r['transaction_date'] == null && r['created_at'] != null) {
              return {...r, 'transaction_date': r['created_at']};
            }
            return r;
          }).toList();
        }
        data[table] = stored;
      } catch (e) {
        throw BackupException('Lỗi khi sao lưu bảng "$table": $e');
      }
    }
    return {
      'format': kBackupFormat,
      'version': kBackupVersion,
      'app_version': kAppVersion,
      'exported_at': DateTime.now().toUtc().toIso8601String(),
      'store_code': storeCode,
      'store_name': storeName,
      'data': data,
    };
  }

  static bool get _isDesktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  static Future<Uint8List> _encodePrettyJsonBytes(Map<String, dynamic> payload) {
    return Isolate.run(() {
      final json = const JsonEncoder.withIndent('  ').convert(payload);
      return Uint8List.fromList(utf8.encode(json));
    });
  }

  static Future<Uint8List> _encodeCompactJsonBytes(Map<String, dynamic> payload) {
    return Isolate.run(() {
      final json = jsonEncode(payload);
      return Uint8List.fromList(utf8.encode(json));
    });
  }

  /// Lưu backup ra file JSON. Trả về đường dẫn / tên file đã lưu.
  /// Trên desktop mở hộp thoại chọn nơi lưu; trên Android mở trình chọn nơi
  /// lưu hệ thống (SAF); trên nền tảng khác lưu vào Documents của app.
  static Future<String> saveToLocalFile(Map<String, dynamic> payload) async {
    final bytes = await _encodePrettyJsonBytes(payload);
    final fileName = 'backup_${_timestampName()}.json';
    if (_isDesktop) {
      final location = await getSaveLocation(
        suggestedName: fileName,
        acceptedTypeGroups: const [XTypeGroup(label: 'JSON', extensions: ['json'])],
      );
      if (location == null) throw const BackupException('Đã hủy lưu file.');
      final file = File(location.path);
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    }
    if (!kIsWeb && Platform.isAndroid) {
      final tmpDir = await getTemporaryDirectory();
      final tmpFile = File('${tmpDir.path}${Platform.pathSeparator}$fileName');
      await tmpFile.writeAsBytes(bytes, flush: true);
      String? saved;
      try {
        saved = await _saveFileChannel.invokeMethod<String>('saveFile', {
          'sourcePath': tmpFile.path,
          'fileName': fileName,
          'mimeType': 'application/json',
        });
      } finally {
        if (tmpFile.existsSync()) {
          try {
            await tmpFile.delete();
          } catch (_) {}
        }
      }
      if (saved == null) throw const BackupException('Đã hủy lưu file.');
      return saved;
    }
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  /// Mở hộp chọn file backup, đọc + giải mã JSON. Trả null nếu người dùng hủy.
  static Future<Map<String, dynamic>?> pickBackupFile() async {
    final file = await openFile(
      acceptedTypeGroups: const [XTypeGroup(label: 'JSON', extensions: ['json'])],
    );
    if (file == null) return null;
    final bytes = await file.readAsBytes();
    return _decodePayloadBytes(bytes);
  }

  static bool _isLargePayloadOrTimeoutError(Object e) {
    final msg = e.toString().toLowerCase();
    return msg.contains('57014') ||
        msg.contains('statement timeout') ||
        msg.contains('timed out') ||
        msg.contains('timeoutexception') ||
        msg.contains('504') ||
        msg.contains('413') ||
        msg.contains('payload too large') ||
        msg.contains('request entity too large');
  }

  /// Kiểm tra + khôi phục dữ liệu từ payload qua RPC atomic; tự động fallback
  /// sang khôi phục theo lô nếu dữ liệu quá lớn vượt timeout/giới hạn RPC.
  static Future<void> restoreFromPayload(
    Map<String, dynamic> payload, {
    required String storeId,
    required String storeCode,
  }) async {
    if (payload['format'] != kBackupFormat) {
      throw const BackupException('File này không phải file backup của ứng dụng.');
    }
    final backupCode = (payload['store_code']?.toString() ?? '').trim().toUpperCase();
    final currentCode = storeCode.trim().toUpperCase();
    if (backupCode != currentCode) {
      throw BackupException(
        'File backup thuộc cửa hàng "$backupCode", không khớp cửa hàng hiện tại '
        '($currentCode). Không thể khôi phục nhầm sang cửa hàng khác.',
      );
    }
    final rawData = payload['data'];
    if (rawData is! Map) {
      throw const BackupException('File backup thiếu dữ liệu.');
    }
    final data = Map<String, dynamic>.from(rawData);

    try {
      await SupabaseService.withRetryOnAuthError(() {
        return SupabaseService.client.rpc('restore_store_data', params: {
          'p_store_id': storeId,
          'p_data': data,
        });
      });
    } catch (e) {
      if (!_isLargePayloadOrTimeoutError(e)) rethrow;
      AppLogger.instance.warning(
        'restore_store_data vuot gioi han RPC, chuyen sang khoi phuc theo lo',
        category: 'backup',
        data: {'error': '$e'},
      );
      await _restoreInBatches(storeId: storeId, data: data);
    }
  }

  static Future<void> _restoreInBatches({
    required String storeId,
    required Map<String, dynamic> data,
  }) async {
    await SupabaseService.withRetryOnAuthError(() {
      return SupabaseService.client.rpc('clear_store_data', params: {
        'p_store_id': storeId,
      });
    });

    final orderRows = (data['repair_orders'] as List?) ?? const [];
    final validOrderIds = orderRows
        .whereType<Map>()
        .map((r) => r['id'])
        .whereType<String>()
        .toSet();

    for (final table in _restoreTableOrder) {
      final rawList = data[table];
      if (rawList is! List || rawList.isEmpty) continue;
      var rows = rawList
          .whereType<Map>()
          .map((r) => Map<String, dynamic>.from(r))
          .toList();
      if (table == 'repair_order_status_history') {
        rows = rows
            .where((r) => validOrderIds.contains(r['repair_order_id']))
            .toList();
      } else {
        rows = rows.map((r) => {...r, 'store_id': storeId}).toList();
      }
      if (rows.isEmpty) continue;

      for (var i = 0; i < rows.length; i += _insertBatchSize) {
        final batch = rows.sublist(i, (i + _insertBatchSize).clamp(0, rows.length));
        await SupabaseService.withRetryOnAuthError(() {
          return SupabaseService.client.from(table).insert(batch);
        });
      }
    }
  }

  /// Sao lưu lên đám mây. Trả về tên file đã lưu trên Storage.
  static Future<String> backupToCloud({
    required String storeId,
    required String storeCode,
    required String storeName,
  }) async {
    final payload = await buildPayload(storeId: storeId, storeCode: storeCode, storeName: storeName);
    final fileName = 'backup_${_timestampName()}.json';
    final path = '$storeId/$fileName';
    final bytes = await _encodeCompactJsonBytes(payload);
    try {
      await SupabaseService.withRetryOnAuthError(() {
        return SupabaseService.client.storage.from(kBackupBucket).uploadBinary(
              path,
              bytes,
              fileOptions: const FileOptions(contentType: 'application/json', upsert: true),
            );
      });
    } catch (e) {
      throw BackupException('Lỗi upload lên Storage ($path, ${bytes.length} bytes): $e');
    }
    await _pruneCloudBackups(storeId);
    return fileName;
  }

  static Future<List<CloudBackupInfo>> listCloudBackups(String storeId) async {
    final items = await SupabaseService.withRetryOnAuthError(() {
      return SupabaseService.client.storage.from(kBackupBucket).list(
            path: storeId,
            searchOptions: const SearchOptions(
              limit: 1000,
              sortBy: SortBy(column: 'created_at', order: 'desc'),
            ),
          );
    });
    return items
        .map((f) => CloudBackupInfo(
              fileName: f.name,
              createdAt: f.createdAt != null ? DateTime.tryParse(f.createdAt!) : null,
            ))
        .toList();
  }

  static Future<Map<String, dynamic>> downloadCloudBackup(String storeId, String fileName) async {
    final bytes = await SupabaseService.withRetryOnAuthError(() {
      return SupabaseService.client.storage
          .from(kBackupBucket)
          .download('$storeId/$fileName');
    });
    return _decodePayloadBytes(bytes);
  }

  static Future<void> deleteCloudBackup(String storeId, String fileName) async {
    await SupabaseService.withRetryOnAuthError(() {
      return SupabaseService.client.storage.from(kBackupBucket).remove(['$storeId/$fileName']);
    });
  }

  /// Xóa TOÀN BỘ dữ liệu nghiệp vụ của cửa hàng (atomic, qua RPC).
  /// Không xóa tài khoản đăng nhập, không xóa store, không xóa file backup.
  static Future<void> clearStoreData(String storeId) async {
    await SupabaseService.withRetryOnAuthError(() {
      return SupabaseService.client.rpc('clear_store_data', params: {
        'p_store_id': storeId,
      });
    });
    try {
      const photosBucket = 'repair-photos';
      const batchLimit = 1000;
      while (true) {
        final files = await SupabaseService.client.storage
            .from(photosBucket)
            .list(path: storeId, searchOptions: const SearchOptions(limit: batchLimit));
        if (files.isEmpty) break;
        final paths = files.map((f) => '$storeId/${f.name}').toList();
        await SupabaseService.client.storage.from(photosBucket).remove(paths);
        if (files.length < batchLimit) break;
      }
    } catch (e) {
      AppLogger.instance.warning('Xoa anh repair-photos that bai', category: 'backup', data: {'error': '$e'});
    }
  }

  /// Giữ tối đa [kMaxCloudBackups] bản gần nhất, xóa các bản cũ hơn.
  static Future<void> _pruneCloudBackups(String storeId) async {
    final items = await SupabaseService.client.storage
        .from(kBackupBucket)
        .list(path: storeId, searchOptions: const SearchOptions(limit: 1000));
    if (items.length <= kMaxCloudBackups) return;
    final sorted = List.of(items)
      ..sort((a, b) => (b.createdAt ?? '').compareTo(a.createdAt ?? ''));
    final toRemove = sorted
        .skip(kMaxCloudBackups)
        .map((f) => '$storeId/${f.name}')
        .toList();
    await SupabaseService.client.storage.from(kBackupBucket).remove(toRemove);
  }

  static Future<Map<String, dynamic>> _decodePayloadBytes(Uint8List bytes) {
    return Isolate.run(() => _decodePayload(utf8.decode(bytes)));
  }

  static Map<String, dynamic> _decodePayload(String text) {
    try {
      final obj = jsonDecode(text);
      if (obj is! Map<String, dynamic>) {
        throw const BackupException('File backup không hợp lệ.');
      }
      return obj;
    } on FormatException {
      throw const BackupException('File backup bị hỏng (không phải JSON hợp lệ).');
    }
  }

  // ─── Local auto-backup ────────────────────────────────────────

  static Future<Directory> _localBackupDir() async {
    final dir = await getApplicationDocumentsDirectory();
    final backupDir = Directory('${dir.path}${Platform.pathSeparator}backups');
    if (!backupDir.existsSync()) await backupDir.create(recursive: true);
    return backupDir;
  }

  /// Tự sao lưu vào thư mục app (không mở dialog). Trả về đường dẫn file.
  static Future<String> backupToLocal({
    required String storeId,
    required String storeCode,
    required String storeName,
  }) async {
    final payload = await buildPayload(storeId: storeId, storeCode: storeCode, storeName: storeName);
    final bytes = await _encodePrettyJsonBytes(payload);
    final dir = await _localBackupDir();
    final file = File('${dir.path}${Platform.pathSeparator}backup_${_timestampName()}.json');
    await file.writeAsBytes(bytes, flush: true);
    await _pruneLocalBackups();
    return file.path;
  }

  static Future<List<CloudBackupInfo>> listLocalBackups() async {
    final dir = await _localBackupDir();
    if (!dir.existsSync()) return const [];
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.json')).toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    return files.map((f) => CloudBackupInfo(
      fileName: f.uri.pathSegments.last,
      createdAt: f.lastModifiedSync(),
    )).toList();
  }

  static Future<Map<String, dynamic>?> loadLocalBackup(String fileName) async {
    final dir = await _localBackupDir();
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    if (!file.existsSync()) return null;
    return _decodePayloadBytes(await file.readAsBytes());
  }

  static Future<void> deleteLocalBackup(String fileName) async {
    final dir = await _localBackupDir();
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    if (file.existsSync()) await file.delete();
  }

  static Future<void> _pruneLocalBackups() async {
    final backups = await listLocalBackups();
    if (backups.length <= kMaxCloudBackups) return;
    for (final b in backups.skip(kMaxCloudBackups)) {
      await deleteLocalBackup(b.fileName);
    }
  }

  static String _timestampName() {
    final now = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${p(now.month)}${p(now.day)}_${p(now.hour)}${p(now.minute)}${p(now.second)}';
  }
}
