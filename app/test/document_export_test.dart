import 'dart:convert';
import 'dart:io';

import 'package:db_client/drivers/export.dart';
import 'package:db_client/drivers/mongodb/mongo_json.dart';
import 'package:db_client/features/documents/export_documents_dialog.dart';
import 'package:db_client/features/results/export_dialog.dart';
import 'package:decimal/decimal.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mongo_dart/mongo_dart.dart' show ObjectId;

void main() {
  final id = ObjectId.fromHexString('65f1c0ffee0000000000abcd');
  final docs = [
    <String, dynamic>{
      '_id': id,
      'n': Int64(5),
      'price': Decimal.parse('19.99'),
      'at': DateTime.utc(2026, 1, 2),
      'tags': ['a', 'b'],
    },
    <String, dynamic>{'_id': id, 'extra': 'x, y\nz'},
  ];

  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('test'));
  tearDown(() => dir.delete(recursive: true));

  Future<String> write(
    Iterable<Map<String, dynamic>> documents,
    ExportFormat format, {
    bool Function()? cancelled,
  }) async {
    final file = File('${dir.path}/out');
    final sink = file.openWrite();
    try {
      await writeDocuments(
        Stream.fromIterable(documents),
        format,
        sink,
        cancelled: cancelled,
      );
    } finally {
      await sink.close();
    }
    return file.readAsString();
  }

  test('Extended JSON keeps BSON types as JSON', () {
    expect(toExtendedJson(docs.first), {
      '_id': {r'$oid': '65f1c0ffee0000000000abcd'},
      'n': {r'$numberLong': '5'},
      'price': {r'$numberDecimal': '19.99'},
      'at': {r'$date': '2026-01-02T00:00:00.000Z'},
      'tags': ['a', 'b'],
    });
    expect(toExtendedJson(double.nan), {r'$numberDouble': 'NaN'});
  });

  test('JSON export is a valid array of documents', () async {
    final decoded = jsonDecode(await write(docs, ExportFormat.json)) as List;
    expect(decoded, hasLength(2));
    expect(decoded.last, {
      '_id': {r'$oid': '65f1c0ffee0000000000abcd'},
      'extra': 'x, y\nz',
    });
    expect(jsonDecode(await write(const [], ExportFormat.json)), isEmpty);
  });

  test('CSV header has fields seen in any document; rows are padded', () async {
    final text = await write(docs, ExportFormat.csv);
    expect(
      text,
      '_id,n,price,at,tags,extra\n'
      "ObjectId('65f1c0ffee0000000000abcd'),5,19.99,"
      "ISODate('2026-01-02T00:00:00.000Z'),"
      '"[ ""a"", ""b"" ]",\n'
      "ObjectId('65f1c0ffee0000000000abcd'),,,,,\"x, y\nz\"",
    );
  });

  test('stops when cancelled', () async {
    final many = List.generate(2000, (i) => <String, dynamic>{'i': i});
    for (final format in [ExportFormat.json, ExportFormat.csv]) {
      await expectLater(
        write(many, format, cancelled: () => true),
        throwsA(isA<ExportCancelled>()),
      );
    }
  });
}
