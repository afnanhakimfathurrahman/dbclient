import 'package:db_client/drivers/document.dart';
import 'package:db_client/drivers/driver.dart';
import 'package:db_client/drivers/mongodb/collection_admin.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records commands; [reply] answers them or throws.
class _FakeDriver implements DocumentDriver {
  _FakeDriver(this.reply);

  final Map<String, dynamic> Function(Map<String, dynamic> command) reply;
  final commands = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> runCommand(
    String database,
    Map<String, dynamic> command,
  ) async {
    commands.add((database, command));
    return {'ok': 1, ...reply(command)};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _users = CollectionInfo(name: 'users', kind: CollectionKind.collection);

void main() {
  group('collectionStats', () {
    test(r'reads $collStats storage stats', () async {
      final driver = _FakeDriver(
        (_) => {
          'cursor': {
            'id': 0,
            'firstBatch': [
              {
                'storageStats': {
                  'count': Int64(1234567),
                  'avgObjSize': 210,
                  'size': 259259070.0,
                  'storageSize': 81920,
                  'nindexes': 3,
                  'totalIndexSize': 40960,
                },
              },
            ],
          },
        },
      );
      final stats = await collectionStats(driver, 'shop', _users);
      expect(driver.commands.single.$2, {
        'aggregate': 'users',
        'pipeline': [
          {
            r'$collStats': {'storageStats': <String, dynamic>{}},
          },
        ],
        'cursor': <String, dynamic>{},
      });
      expect(stats.documents, 1234567);
      expect(stats.averageSize, 210);
      expect(stats.dataSize, 259259070);
      expect(stats.storageSize, 81920);
      expect(stats.indexes, 3);
      expect(stats.indexSize, 40960);
    });

    test('views and errors give empty stats', () async {
      final driver = _FakeDriver(
        (_) => throw const DriverException('not authorized'),
      );
      final stats = await collectionStats(driver, 'shop', _users);
      expect(stats.documents, isNull);
      final view = await collectionStats(
        driver,
        'shop',
        const CollectionInfo(name: 'v', kind: CollectionKind.view),
      );
      expect(view.storageSize, isNull);
      expect(driver.commands, hasLength(1));
    });
  });

  group('dropCollections', () {
    test('drops each, reports failures, treats missing as dropped', () async {
      final driver = _FakeDriver((command) {
        switch (command['drop']) {
          case 'locked':
            throw const DriverException('not authorized', code: 'Unauthorized');
          case 'gone':
            throw const DriverException('ns not found');
        }
        return {};
      });
      final dropped = <String>[];
      final failed = await dropCollections(driver, 'shop', [
        'a',
        'locked',
        'gone',
        'b',
      ], onDropped: dropped.add);
      expect(
        [for (final (db, c) in driver.commands) '$db.${c['drop']}'],
        ['shop.a', 'shop.locked', 'shop.gone', 'shop.b'],
      );
      expect(dropped, ['a', 'gone', 'b']);
      expect(failed.keys, ['locked']);
      expect(failed['locked']!.message, 'not authorized');
    });

    test('stops when cancelled', () async {
      final driver = _FakeDriver((_) => {});
      var cancelled = false;
      await dropCollections(
        driver,
        'shop',
        ['a', 'b', 'c'],
        onDropped: (_) => cancelled = true,
        cancelled: () => cancelled,
      );
      expect(driver.commands, hasLength(1));
    });
  });

  test('formatBytes and formatCount', () {
    expect(formatBytes(null), '—');
    expect(formatBytes(512), '512 B');
    expect(formatBytes(1500), '1.50 kB');
    expect(formatBytes(81920), '81.9 kB');
    expect(formatBytes(259259070), '259 MB');
    expect(formatCount(1234567), '1,234,567');
    expect(formatCount(12), '12');
    expect(formatCount(-1000), '-1,000');
  });
}
