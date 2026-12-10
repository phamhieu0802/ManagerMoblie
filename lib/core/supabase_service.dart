import 'dart:async';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'app_config.dart';
import 'app_logger.dart';

class SupabaseService {
  SupabaseService._();

  static Future<void> init() async {
    await Supabase.initialize(
      url: AppConfig.supabaseUrl,
      publishableKey: AppConfig.supabaseAnonKey,
      authOptions: const FlutterAuthClientOptions(
        authFlowType: AuthFlowType.pkce,
      ),
    );
  }

  static SupabaseClient get client => Supabase.instance.client;
  static GoTrueClient get auth => client.auth;
  static User? get currentUser => client.auth.currentUser;

  /// Chủ động refresh JWT + cập nhật token cho Realtime để tránh lỗi hết phiên.
  /// KHÔNG tự ngắt kết nối Realtime định kỳ: mỗi lần disconnect()/connect()
  /// khiến toàn bộ channel subscribe lại cùng lúc, gây hàng loạt
  /// `RealtimeSubscribeException(status: timedOut)` trong log.
  /// Gọi định kỳ từ timer trong main.dart và mỗi khi app resume.
  static Future<void> ensureFreshSession() async {
    try {
      final session = auth.currentSession;
      if (session == null) return;
      final expiresAt = session.expiresAt;
      final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final needsRefresh = expiresAt == null || nowSeconds >= (expiresAt - 300);
      if (needsRefresh) {
        try {
          await auth.refreshSession();
        } catch (e) {
          AppLogger.instance.warning(
            'JWT refresh thất bại (có thể refresh_token hết hạn): $e',
            category: 'auth',
          );
        }
      }
      await refreshRealtimeAuth();
    } catch (_) {}
  }

  /// Chỉ reconnect Realtime khi socket đang thực sự rớt
  /// (connState không phải open/connecting). Nếu còn sống, chỉ đẩy token mới —
  /// tránh bão subscribe gây lỗi kết nối định kỳ như trong log.
  static Future<void> reconnectRealtimeIfNeeded() async {
    try {
      final rt = client.realtime;
      // Luôn refresh JWT (nếu sắp/hết hạn) + đẩy token mới lên socket, kể cả
      // khi socket đang mở: các channel join lúc này mới không bị server từ
      // chối vì "InvalidJWTToken: Token has expired".
      await ensureFreshSession();
      final state = rt.connState;
      if (state == SocketStates.open || state == SocketStates.connecting) {
        return;
      }
      try {
        // ignore: invalid_use_of_internal_member
        rt.connect();
      } catch (_) {}
    } catch (_) {}
  }

  /// Đẩy access token mới nhất vào Realtime để các channel đang subscribe
  /// không bị server từ chối vì JWT đã hết hạn.
  static Future<void> refreshRealtimeAuth() async {
    final token = auth.currentSession?.accessToken;
    if (token == null) return;
    try {
      // ignore: invalid_use_of_internal_member
      await client.realtime.setAuth(token);
    } catch (_) {}
  }

  static bool _realtimeResetting = false;

  /// Ép kết nối Realtime khởi động lại HOÀN TOÀN (disconnect → connect →
  /// setAuth). Dùng khi stream retry nhiều lần vẫn không phục hồi: trong
  /// trường hợp socket "mềm" — `connState` vẫn báo `open` nhưng thực tế đã
  /// mất kết nối (không nhận heartbeat / server đóng âm thầm) — thì
  /// [reconnectRealtimeIfNeeded] không làm gì vì thấy `open`, channel mới cứ
  /// join rồi timedOut → dữ liệu đứng mãi. Bảo vệ bằng cờ để nhiều stream
  /// cùng dùng 1 socket không đồng loạt reset gây chao đảo.
  static Future<void> resetRealtime() async {
    if (_realtimeResetting) return;
    _realtimeResetting = true;
    final rt = client.realtime;
    try {
      await ensureFreshSession();
    } catch (_) {}
    try {
      // ignore: invalid_use_of_internal_member
      await rt.disconnect();
    } catch (_) {}
    // Đợi socket đóng hẳn trước khi mở lại.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    try {
      // ignore: invalid_use_of_internal_member
      await rt.connect();
    } catch (_) {}
    try {
      final token = auth.currentSession?.accessToken;
      if (token != null) {
        // ignore: invalid_use_of_internal_member
        await rt.setAuth(token);
      }
    } catch (_) {}
    _realtimeResetting = false;
  }

  /// true nếu message lỗi cho thấy JWT/token đã hết hạn.
  static bool isAuthExpiredError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('jwt expired') ||
        msg.contains('jwt is expired') ||
        msg.contains('pgrst303') ||
        msg.contains('token has expired') ||
        msg.contains('invalid jwt');
  }

  /// PostgREST cắt mỗi request ở max-rows (mặc định 1000). Query không phân
  /// trang sẽ sót mọi dòng sau mốc đó.
  static const int postgrestPageSize = 1000;
  static int _realtimeChannelSeq = 0;

  /// Lặp `.range` cho tới khi server trả về trang rỗng (`rows.isEmpty`).
  /// [buildPage] phải gắn `order` ổn định (thêm tie-breaker `id`) rồi `.range(from, to)`.
  /// Dùng `offset += rows.length` thay vì dừng sớm khi `rows.length < pageSize`
  /// để vẫn lấy đủ ngay cả khi PostgREST `db-max-rows` được cấu hình nhỏ hơn
  /// [pageSize] (vd 500), và tự refresh JWT nếu hết hạn giữa chừng.
  static Future<List<Map<String, dynamic>>> fetchAllPages(
    Future<dynamic> Function(int from, int to) buildPage, {
    int pageSize = postgrestPageSize,
  }) async {
    final all = <Map<String, dynamic>>[];
    var offset = 0;
    while (offset < 1000000) {
      final page = await withRetryOnAuthError(
        () => buildPage(offset, offset + pageSize - 1),
      );
      final rows = List<Map<String, dynamic>>.from(page as List);
      if (rows.isEmpty) break;
      all.addAll(rows);
      offset += rows.length;
    }
    return all;
  }

  /// Thay thế cho `.from(table).stream(primaryKey: ...)` (vốn chỉ query 1 lần
  /// tối đa 1000 dòng đầu từ PostgREST). Stream này:
  /// 1. Tải toàn bộ dữ liệu bằng [fetchAllPages] (không giới hạn 1000 dòng).
  /// 2. Lắng nghe `postgres_changes` (INSERT/UPDATE/DELETE) để cập nhật ngay
  ///    trên bộ nhớ mà không phải tải lại cả bảng.
  /// 3. Tự kết nối lại khi rớt mạng/hết JWT (bọc bởi [autoReconnectStream]) và
  ///    tải lại đầy đủ khi socket reconnect.
  static Stream<List<Map<String, dynamic>>> paginatedRealtimeStream({
    required String table,
    required Future<dynamic> Function(int from, int to) buildPage,
    String primaryKey = 'id',
    String label = 'realtime_paged',
    PostgresChangeFilter? realtimeFilter,
    bool Function(Map<String, dynamic> row)? rowFilter,
    int Function(Map<String, dynamic> a, Map<String, dynamic> b)? comparator,
  }) {
    return autoReconnectStream<List<Map<String, dynamic>>>(() {
      late final StreamController<List<Map<String, dynamic>>> controller;
      RealtimeChannel? channel;
      var cancelled = false;
      var wasSubscribed = false;
      var streamData = <Map<String, dynamic>>[];

      void emitCurrent() {
        if (cancelled || controller.isClosed) return;
        if (comparator != null) {
          streamData.sort(comparator);
        }
        controller.add(List<Map<String, dynamic>>.from(streamData));
      }

      Future<void> loadAll() async {
        try {
          final rows = await fetchAllPages(buildPage);
          if (cancelled || controller.isClosed) return;
          streamData = rowFilter == null ? rows : rows.where(rowFilter).toList();
          emitCurrent();
        } catch (e, st) {
          if (!cancelled && !controller.isClosed) {
            controller.addError(e, st);
          }
        }
      }

      controller = StreamController<List<Map<String, dynamic>>>(
        onListen: () {
          final topic = 'paged_${table}_${++_realtimeChannelSeq}';
          channel = client.channel(topic);
          channel!
              .onPostgresChanges(
                event: PostgresChangeEvent.all,
                schema: 'public',
                table: table,
                filter: realtimeFilter,
                callback: (payload) {
                  if (cancelled) return;
                  switch (payload.eventType) {
                    case PostgresChangeEvent.insert:
                      final rec = Map<String, dynamic>.from(payload.newRecord);
                      if (rowFilter != null && !rowFilter(rec)) return;
                      final idx = streamData.indexWhere(
                        (r) => r[primaryKey] == rec[primaryKey],
                      );
                      if (idx >= 0) {
                        streamData[idx] = rec;
                      } else {
                        streamData.add(rec);
                      }
                      emitCurrent();
                      break;
                    case PostgresChangeEvent.update:
                      final rec = Map<String, dynamic>.from(payload.newRecord);
                      final idx = streamData.indexWhere(
                        (r) => r[primaryKey] == rec[primaryKey],
                      );
                      if (rowFilter != null && !rowFilter(rec)) {
                        if (idx >= 0) {
                          streamData.removeAt(idx);
                          emitCurrent();
                        }
                        return;
                      }
                      if (idx >= 0) {
                        streamData[idx] = rec;
                      } else {
                        streamData.add(rec);
                      }
                      emitCurrent();
                      break;
                    case PostgresChangeEvent.delete:
                      final oldRec = payload.oldRecord;
                      final pkVal = oldRec[primaryKey];
                      final before = streamData.length;
                      streamData.removeWhere((r) => r[primaryKey] == pkVal);
                      if (streamData.length != before) {
                        emitCurrent();
                      }
                      break;
                    case PostgresChangeEvent.all:
                      break;
                  }
                },
              )
              .subscribe((status, [error]) {
                if (cancelled || controller.isClosed) return;
                switch (status) {
                  case RealtimeSubscribeStatus.subscribed:
                    if (wasSubscribed) {
                      unawaited(loadAll());
                    }
                    wasSubscribed = true;
                    break;
                  case RealtimeSubscribeStatus.timedOut:
                  case RealtimeSubscribeStatus.channelError:
                    controller.addError(
                      RealtimeSubscribeException(status, error),
                    );
                    break;
                  case RealtimeSubscribeStatus.closed:
                    if (!cancelled) {
                      controller.addError(
                        RealtimeSubscribeException(status, error),
                      );
                    }
                    break;
                }
              });
          unawaited(loadAll());
        },
        onCancel: () {
          cancelled = true;
          final ch = channel;
          channel = null;
          if (ch != null) {
            unawaited(client.removeChannel(ch));
          }
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
        },
      );

      return controller.stream;
    }, label: label);
  }

  /// Stream tín hiệu nhẹ chỉ lắng nghe thay đổi bảng qua `postgres_changes`
  /// (không tải 1000 dòng ban đầu như `.stream()`), dùng cho các màn hình tự
  /// query bằng [fetchAllPages] khi có thay đổi (VD: Dashboard, Báo cáo S1A).
  static Stream<void> tableChangeSignalStream({
    required String table,
    String label = 'signal',
  }) {
    return autoReconnectStream<void>(() {
      late final StreamController<void> controller;
      RealtimeChannel? channel;
      var cancelled = false;
      var wasSubscribed = false;

      controller = StreamController<void>(
        onListen: () {
          final topic = 'sig_${table}_${++_realtimeChannelSeq}';
          channel = client.channel(topic);
          channel!
              .onPostgresChanges(
                event: PostgresChangeEvent.all,
                schema: 'public',
                table: table,
                callback: (_) {
                  if (!cancelled && !controller.isClosed) {
                    controller.add(null);
                  }
                },
              )
              .subscribe((status, [error]) {
                if (cancelled || controller.isClosed) return;
                switch (status) {
                  case RealtimeSubscribeStatus.subscribed:
                    if (wasSubscribed) {
                      controller.add(null);
                    }
                    wasSubscribed = true;
                    break;
                  case RealtimeSubscribeStatus.timedOut:
                  case RealtimeSubscribeStatus.channelError:
                  case RealtimeSubscribeStatus.closed:
                    if (!cancelled) {
                      controller.addError(
                        RealtimeSubscribeException(status, error),
                      );
                    }
                    break;
                }
              });
        },
        onCancel: () {
          cancelled = true;
          final ch = channel;
          channel = null;
          if (ch != null) {
            unawaited(client.removeChannel(ch));
          }
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
        },
      );

      return controller.stream;
    }, label: label);
  }

  /// Thực thi query, tự động refresh + retry 1 lần nếu lỗi auth.
  static Future<T> withRetryOnAuthError<T>(Future<T> Function() fn) async {
    try {
      return await fn();
    } catch (e) {
      if (isAuthExpiredError(e)) {
        await ensureFreshSession();
        return await fn();
      }
      rethrow;
    }
  }
}

/// Bọc 1 Supabase Realtime stream (`.stream()`) để TỰ KẾT NỐI LẠI khi stream
/// lỗi hoặc bị đóng.
///
/// Bối cảnh: khi socket Realtime đang rớt trong lúc reconnect, `phx_join` bị
/// buffer chờ nhưng `Push.startTimeout` (10s) vẫn chạy → channel rơi vào
/// `timedOut` → `SupabaseStreamBuilder` phát lỗi cho stream. Stream đó KHÔNG
/// tự hồi phục (re-listen chỉ quay lại `_streamController` cũ đã chết, không
/// tạo channel mới), nên màn hình cứ hiện "mất kết nối" mãi cho tới khi mở
/// lại màn hình.
///
/// Hàm này âm thầm hủy stream cũ, đợi [initialBackoff] (tăng dần tới
/// [maxBackoff]) rồi tạo stream mới bằng [create]. Stream trả về là broadcast
/// có replay dữ liệu cuối: UI không bao giờ bị treo vòng xoay khi rebuild, và
/// lỗi realtime không bao giờ vọt lên màn hình dưới dạng "Lỗi tải dữ liệu".
/// Stream tự dừng khi không còn ai lắng nghe (tránh rò rỉ channel).
Stream<T> autoReconnectStream<T>(
  Stream<T> Function() create, {
  String label = 'realtime',
  Duration initialBackoff = const Duration(seconds: 2),
  Duration maxBackoff = const Duration(seconds: 30),
}) {
  StreamSubscription<T>? sub;
  Timer? retryTimer;
  T? last;
  var hasData = false;
  var retryCount = 0;
  var stopped = true;
  var subscribing = false;
  final currentListeners = <MultiStreamController<T>>{};

  late void Function() scheduleRetry;
  late Future<void> Function() subscribe;

  /// Phát 1 event tới TẤT CẢ subscriber đang lắng nghe.
  void emit(T value) {
    last = value;
    hasData = true;
    for (final l in [...currentListeners]) {
      l.add(value);
    }
  }

  scheduleRetry = () {
    if (stopped) return;
    retryTimer?.cancel();
    // Giới hạn retry: sau 20 lần (tối đa ~30s backoff × 20 ≈ 10 phút),
    // dừng để tránh loop vô tận khi refresh_token hết hạn.
    if (retryCount > 20) {
      AppLogger.instance.warning(
        'Realtime "$label": quá nhiều retry ($retryCount), dừng.',
        category: 'realtime_retry',
      );
      stopped = true;
      return;
    }
    final shift = (retryCount - 1).clamp(0, 6);
    final ms = (initialBackoff.inMilliseconds * (1 << shift))
        .clamp(1, maxBackoff.inMilliseconds);
    retryTimer = Timer(Duration(milliseconds: ms), subscribe);
  };

  subscribe = () async {
    if (stopped || subscribing) return;
    subscribing = true;
    try {
      sub?.cancel();
      sub = null;
      // Refresh JWT (nếu sắp/hết hạn) TRƯỚC khi (re)subscribe: nếu token đã
      // hết hạn, server sẽ từ chối với "InvalidJWTToken: Token has expired"
      // và stream cứ lặp lại lỗi mãi tới khi token được refresh.
      try {
        await SupabaseService.ensureFreshSession();
      } catch (_) {
        // Refresh thất bại — có thể refresh_token hết hạn.
        // Vẫn subscribe với token hiện tại: nếu cũng hết hạn, onError sẽ xử lý.
        // Giới hạn retry tránh loop vô tận.
        if (retryCount > 5) {
          AppLogger.instance.warning(
            'Realtime "$label": JWT refresh thất bại liên tiếp, dừng retry.',
            category: 'realtime_retry',
          );
          stopped = true;
          return;
        }
      }
      if (stopped) return;
      // Đảm bảo socket Realtime thực sự SỐNG trước khi tạo channel mới.
      // Khi socket rớt (vd: WebSocket đóng bất thường code 1006/1001, hay
      // `RealtimeSubscribeException(status: channelError)`) mà vẫn subscribe
      // trên socket chết, phx_join bị buffer rồi timedOut → lỗi cứ lặp lại
      // mãi. Vài lần retry đầu: reconnect socket nếu nó đã đóng rõ ràng. Nếu
      // vẫn lỗi nhiều lần (socket "mềm" báo `open` nhưng thực tế mất kết nối)
      // thì ép reset toàn bộ socket để channel mới join lên kết nối tươi.
      try {
        if (retryCount > 2) {
          await SupabaseService.resetRealtime();
        } else {
          await SupabaseService.reconnectRealtimeIfNeeded();
        }
      } catch (_) {
        // Không chặn subscribe: vẫn thử tạo channel mới, onError sẽ tự retry.
      }
      if (stopped) return;
      sub = create().listen(
        (value) {
          retryCount = 0;
          emit(value);
        },
        onError: (Object e) {
          retryCount++;
          // Ghi log nhẹ nhàng để không làm nhiễu màn hình Log: chỉ 1 dòng info
          // lần đầu rớt kết nối (không alarm), và 1 dòng warning mỗi 30 lần
          // retry để theo dõi khi mất kết nối kéo dài.
          if (retryCount == 1) {
            AppLogger.instance.info(
              'Realtime "$label": mất kết nối, tự kết nối lại.',
              category: 'realtime_retry',
              data: {'error': '$e', 'attempt': retryCount},
            );
          } else if (retryCount % 30 == 0) {
            AppLogger.instance.warning(
              'Realtime "$label" vẫn chưa phục hồi sau $retryCount lần.',
              category: 'realtime_retry',
              data: {'error': '$e', 'attempt': retryCount},
            );
          }
          // Nếu là JWT expired, force refresh trước khi retry
          if (SupabaseService.isAuthExpiredError(e)) {
            SupabaseService.ensureFreshSession().whenComplete(() {
              scheduleRetry();
            });
          } else {
            scheduleRetry();
          }
        },
        onDone: scheduleRetry,
      );
    } catch (e) {
      retryCount++;
      scheduleRetry();
    } finally {
      subscribing = false;
    }
  };

  // Dùng Stream.multi thay vì StreamController.broadcast(onListen: ...):
  // onListen của broadcast controller chỉ được gọi cho subscriber ĐẦU TIÊN
  // (Dart SDK stream_controller.dart:168) nên "replay dữ liệu gần nhất" cho
  // subscriber mới (VD: dropdown chuông thông báo mở ra khi badge đã có dữ
  // liệu) không bao giờ chạy → bảng thông báo hiện trống dù badge đang đếm.
  // Stream.multi gọi lại onListen cho TỪNG subscriber, cho phép replay `last`
  // ngay khi có người nghe mới (xem ví dụ "repeatLatest" trong Dart SDK
  // stream.dart:441). Kết nối realtime chỉ tồn tại khi có >= 1 subscriber.
  return Stream.multi((listener) {
    currentListeners.add(listener);
    if (stopped) {
      stopped = false;
      subscribe();
    } else if (hasData) {
      listener.add(last as T);
    }
    listener.onCancel = () {
      currentListeners.remove(listener);
      if (currentListeners.isEmpty) {
        stopped = true;
        retryTimer?.cancel();
        sub?.cancel();
        sub = null;
      }
    };
  });
}
