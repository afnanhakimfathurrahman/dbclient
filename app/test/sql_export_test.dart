import 'dart:async';
import 'dart:io';

import 'package:db_client/drivers/driver.dart';
import 'package:db_client/drivers/export.dart';
import 'package:db_client/drivers/sql_splitter.dart';
import 'package:db_client/features/results/export_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

/// Streams [rows] rows of (i, 'row i'), awaiting [onRow] like a driver that
/// can pause; [stopped] records that the statement was cut short.
class _StreamingDriver implements SqlDriver {
  _StreamingDriver(this.rows);

  final int rows;
  bool stopped = false;

  @override
  Future<int> executeStream(
    String sql, {
    required void Function(List<ResultColumn> columns) onColumns,
    required FutureOr<void> Function(List<Object?> row) onRow,
  }) async {
    onColumns(const [
      ResultColumn(name: 'id', dataType: 'int4'),
      ResultColumn(name: 'name', dataType: 'text'),
    ]);
    try {
      for (var i = 0; i < rows; i++) {
        await onRow([i, 'row $i']);
      }
    } catch (_) {
      stopped = true;
      rethrow;
    }
    return rows;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('test'));
  tearDown(() => dir.delete(recursive: true));

  Future<String> export(
    _StreamingDriver driver,
    ExportFormat format, {
    bool Function()? cancelled,
    void Function(int)? onProgress,
  }) async {
    final file = File('${dir.path}/out');
    final sink = file.openWrite();
    try {
      await writeQuery(
        sink,
        driver,
        'SELECT 1',
        format,
        cancelled: cancelled,
        onProgress: onProgress,
      );
    } finally {
      await sink.close();
    }
    return file.readAsString();
  }

  test('streamed export is the same text as exporting the result', () async {
    for (final rows in [0, 3, 1200]) {
      final result = QueryResult(
        columns: const [
          ResultColumn(name: 'id', dataType: 'int4'),
          ResultColumn(name: 'name', dataType: 'text'),
        ],
        rows: [
          for (var i = 0; i < rows; i++) [i, 'row $i'],
        ],
        affectedRows: 0,
        elapsed: Duration.zero,
        truncated: false,
      );
      for (final format in ExportFormat.values) {
        expect(
          await export(_StreamingDriver(rows), format),
          ResultExporter.export(result, format),
          reason: '$format, $rows rows',
        );
      }
    }
  });

  test('reports progress and stops the statement when cancelled', () async {
    final progress = <int>[];
    final driver = _StreamingDriver(5000);
    await expectLater(
      export(
        driver,
        ExportFormat.csv,
        onProgress: progress.add,
        cancelled: () => progress.length >= 2,
      ),
      throwsA(isA<ExportCancelled>()),
    );
    expect(progress, [500, 1000]);
    expect(driver.stopped, isTrue);
  });

  test('only read-only statements are run again', () {
    for (final sql in [
      'SELECT * FROM users',
      '  -- note\n select 1',
      '(SELECT 1) UNION (SELECT 2)',
      'WITH t AS (SELECT 1) SELECT * FROM t',
      "SELECT 'delete me' AS label",
      'VALUES (1), (2)',
      'SHOW TABLES',
      'EXPLAIN SELECT 1',
    ]) {
      expect(isReadOnlyQuery(sql), isTrue, reason: sql);
    }
    for (final sql in [
      'INSERT INTO t VALUES (1) RETURNING *',
      'UPDATE t SET a = 1 RETURNING *',
      'DELETE FROM t RETURNING id',
      'WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d',
      'SELECT * INTO backup FROM t',
      'EXPLAIN ANALYZE DELETE FROM t',
      'CALL refresh()',
      '',
    ]) {
      expect(isReadOnlyQuery(sql), isFalse, reason: sql);
    }
  });
}
