import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:repair_shop_app/core/supabase_service.dart';
import 'package:repair_shop_app/features/finance/screens/salary_screen.dart';

void main() {
  group('Pagination (>1000 rows)', () {
    test('fetchAllPages fetches all 2500 rows even when server max-rows < pageSize', () async {
      final totalRows = List.generate(
        2500,
        (i) => <String, dynamic>{'id': 'id_$i', 'seq': i},
      );

      for (final serverCap in [1000, 500, 333]) {
        final fetched = await SupabaseService.fetchAllPages((from, to) async {
          if (from >= totalRows.length) return <Map<String, dynamic>>[];
          final end = (from + serverCap).clamp(0, totalRows.length);
          final cappedEnd = (to + 1).clamp(0, end);
          return totalRows.sublist(from, cappedEnd);
        });

        expect(fetched.length, 2500, reason: 'Failed for serverCap=$serverCap');
        expect(fetched.first['id'], 'id_0');
        expect(fetched.last['id'], 'id_2499');
      }
    });
  });

  group('S1A Report & PDF (>1000 orders)', () {
    test('groupS1aOrdersByMonth groups by local month without dropping boundary orders', () {
      final orders = [
        {
          'code': 'SC001',
          // 2026-05-01 01:00 local (+07:00) == 2026-04-30 18:00 UTC
          'delivered_at': DateTime(2026, 5, 1, 1, 0).toUtc().toIso8601String(),
          'final_cost': 100000,
        },
        {
          'code': 'SC002',
          'delivered_at': DateTime(2026, 5, 15, 12, 0).toUtc().toIso8601String(),
          'final_cost': 200000,
        },
      ];

      final grouped = ReportSection.groupS1aOrdersByMonth(orders, month: 5);
      expect(grouped[5]?.length, 2);
    });

    test('buildS1aPdfBytes generates valid PDF for 2500 orders (>20 pages)', () async {
      final orders = List.generate(2500, (i) {
        final day = (i % 28) + 1;
        return <String, dynamic>{
          'code': 'SC2605${i.toString().padLeft(4, '0')}',
          'delivered_at': DateTime(2026, 5, day, 10, 0).toUtc().toIso8601String(),
          'final_cost': 150000,
          'estimated_cost': 150000,
          'payment_method': 'cash',
        };
      });

      final regularBytes = File('assets/fonts/NotoSans-Regular.ttf').readAsBytesSync();
      final boldBytes = File('assets/fonts/NotoSans-Bold.ttf').readAsBytesSync();
      final font = pw.Font.ttf(ByteData.sublistView(regularBytes));
      final bold = pw.Font.ttf(ByteData.sublistView(boldBytes));

      final detailedBytes = await ReportSection.buildS1aPdfBytes(
        orders: orders,
        year: 2026,
        month: 5,
        groupByDay: false,
        storeInfo: const {
          'name': 'Test Store',
          'address': '123 Test St',
          'tax_code': '0123456789',
        },
        font: font,
        bold: bold,
      );

      expect(detailedBytes.length, greaterThan(10000));
      expect(utf8.decode(detailedBytes.take(5).toList()), '%PDF-');

      final groupedBytes = await ReportSection.buildS1aPdfBytes(
        orders: orders,
        year: 2026,
        month: 5,
        groupByDay: true,
        storeInfo: const {
          'name': 'Test Store',
          'address': '123 Test St',
          'tax_code': '0123456789',
        },
        font: font,
        bold: bold,
      );
      expect(utf8.decode(groupedBytes.take(5).toList()), '%PDF-');
    });
  });

  group('JSON Backup (>1000 orders)', () {
    test('JSON round-trip preserves 2500 repair orders and related history', () {
      final orders = List.generate(
        2500,
        (i) => {
          'id': 'order-$i',
          'code': 'SC2605${i.toString().padLeft(4, '0')}',
          'final_cost': 200000,
          'status': 'delivered',
        },
      );
      final history = List.generate(
        5000,
        (i) => {
          'id': 'hist-$i',
          'repair_order_id': 'order-${i % 2500}',
          'status': 'delivered',
        },
      );
      final payload = {
        'format': 'repair_shop_backup',
        'version': 1,
        'store_code': 'TEST01',
        'data': {
          'repair_orders': orders,
          'repair_order_status_history': history,
        },
      };

      final encoded = const JsonEncoder.withIndent('  ').convert(payload);
      final decoded = jsonDecode(utf8.decode(utf8.encode(encoded))) as Map<String, dynamic>;
      final data = decoded['data'] as Map<String, dynamic>;

      expect((data['repair_orders'] as List).length, 2500);
      expect((data['repair_order_status_history'] as List).length, 5000);
    });
  });
}
