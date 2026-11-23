import 'package:db_client/ai/mongo_assistant.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeMongoSchemaSource implements MongoSchemaSource {
  FakeMongoSchemaSource(this.data);

  /// collection -> field names.
  final Map<String, List<String>> data;
  final fieldRequests = <String>[];

  @override
  Future<List<String>> collections() async => data.keys.toList();

  @override
  Future<List<String>> fields(String collection) async {
    fieldRequests.add(collection);
    return data[collection]!;
  }
}

MongoRequest request(String instruction, {String? currentQuery}) =>
    MongoRequest(
      instruction: instruction,
      database: 'shop',
      currentQuery: currentQuery,
    );

void main() {
  test(
    'describes collections with their fields, skipping system ones',
    () async {
      final source = FakeMongoSchemaSource({
        'orders': ['_id', 'total', 'customerId'],
        'customers': ['_id', 'name'],
        'system.views': ['_id'],
      });
      final schema = await MongoAssistant.describeSchema(
        source,
        request('newest orders'),
      );
      expect(schema, contains('orders { _id, total, customerId }'));
      expect(schema, contains('customers { _id, name }'));
      expect(schema, isNot(contains('system.views')));
    },
  );

  test('details mentioned collections first, others by name only', () async {
    final data = {
      for (var i = 0; i < MongoAssistant.maxDetailedCollections + 5; i++)
        'c$i': ['_id'],
      'invoices': ['_id', 'amount'],
    };
    final source = FakeMongoSchemaSource(data);
    final schema = await MongoAssistant.describeSchema(
      source,
      request('unpaid invoice totals'),
    );
    expect(source.fieldRequests, contains('invoices'));
    expect(
      source.fieldRequests,
      hasLength(MongoAssistant.maxDetailedCollections),
    );
    expect(schema, contains('invoices { _id, amount }'));
    expect(schema, contains('Other collections (fields not shown):'));
  });

  test('prompt carries the database, current query and error', () {
    final prompt = MongoAssistant.userPrompt(
      const MongoRequest(
        instruction: 'fix it',
        database: 'shop',
        currentQuery: r'db.orders.find({ total: { $gt: 1 })',
        lastError: 'Unexpected )',
      ),
      'orders { _id }',
    );
    expect(prompt, contains('Database: shop'));
    expect(prompt, contains('db.orders.find'));
    expect(prompt, contains('Unexpected )'));
    expect(prompt, contains('Request: fix it'));
  });
}
