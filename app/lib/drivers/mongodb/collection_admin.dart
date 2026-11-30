/// Collection housekeeping for the database page: sizes per collection and
/// dropping collections, one or many. Both go through
/// [DocumentDriver.runCommand], so read-only connections refuse the drop.
library;

import 'package:fixnum/fixnum.dart';

import '../document.dart';
import '../driver.dart';

/// Sizes of a collection, as Compass shows them; null where unknown (views).
class CollectionStats {
  const CollectionStats({
    this.documents,
    this.averageSize,
    this.dataSize,
    this.storageSize,
    this.indexes,
    this.indexSize,
  });

  final int? documents;

  /// Average document size, in bytes.
  final int? averageSize;

  /// Uncompressed size of the documents, in bytes.
  final int? dataSize;

  /// Size on disk, in bytes.
  final int? storageSize;
  final int? indexes;

  /// Size of all indexes on disk, in bytes.
  final int? indexSize;
}

int? _int(Object? value) => switch (value) {
  final int n => n,
  final Int64 n => n.toInt(),
  final num n when n.isFinite => n.round(),
  _ => null,
};

/// [collection]'s sizes from `$collStats` (MongoDB 3.4+). Views and
/// collections the user may not read give empty stats rather than errors.
Future<CollectionStats> collectionStats(
  DocumentDriver driver,
  String database,
  CollectionInfo collection,
) async {
  if (collection.kind == CollectionKind.view) return const CollectionStats();
  try {
    final reply = await driver.runCommand(database, {
      'aggregate': collection.name,
      'pipeline': [
        {
          r'$collStats': {'storageStats': <String, dynamic>{}},
        },
      ],
      'cursor': <String, dynamic>{},
    });
    final batch = (reply['cursor'] as Map?)?['firstBatch'];
    final first = batch is List && batch.isNotEmpty ? batch.first : null;
    final stats = first is Map ? first['storageStats'] : null;
    if (stats is! Map) return const CollectionStats();
    return CollectionStats(
      documents: _int(stats['count']),
      averageSize: _int(stats['avgObjSize']),
      dataSize: _int(stats['size']),
      storageSize: _int(stats['storageSize']),
      indexes: _int(stats['nindexes']),
      indexSize: _int(stats['totalIndexSize']),
    );
  } on DriverException {
    return const CollectionStats();
  }
}

/// Drops [names] in [database], one after the other, and returns the ones
/// that failed with their error; the others are gone. Stops early when
/// [cancelled] turns true.
Future<Map<String, DriverException>> dropCollections(
  DocumentDriver driver,
  String database,
  List<String> names, {
  void Function(String name)? onDropped,
  bool Function()? cancelled,
}) async {
  final failed = <String, DriverException>{};
  for (final name in names) {
    if (cancelled?.call() ?? false) break;
    try {
      await driver.runCommand(database, {'drop': name});
      onDropped?.call(name);
    } on DriverException catch (e) {
      // Already gone counts as dropped.
      if (e.code == 'NamespaceNotFound' || e.message == 'ns not found') {
        onDropped?.call(name);
      } else {
        failed[name] = e;
      }
    }
  }
  return failed;
}

/// Bytes as Compass shows them: `0 B`, `12.3 kB`, `4.5 MB`.
String formatBytes(int? bytes) {
  if (bytes == null) return '—';
  const units = ['B', 'kB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1000 && unit < units.length - 1) {
    value /= 1000;
    unit++;
  }
  final text = unit == 0 || value >= 100
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(value >= 10 ? 1 : 2);
  return '$text ${units[unit]}';
}

/// Counts with thousands separators: `1,234,567`.
String formatCount(int? n) {
  if (n == null) return '—';
  final digits = n.abs().toString();
  final out = StringBuffer(n < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
    out.write(digits[i]);
  }
  return out.toString();
}
