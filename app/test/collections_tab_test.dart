import 'package:db_client/drivers/document.dart';
import 'package:db_client/state/workspace_tabs.dart';
import 'package:flutter_test/flutter_test.dart';

/// Lists two collections and answers `$collStats`.
class _FakeDriver implements DocumentDriver {
  @override
  Future<List<CollectionInfo>> listCollections(String database) async => const [
    CollectionInfo(name: 'orders', kind: CollectionKind.collection),
    CollectionInfo(name: 'users', kind: CollectionKind.collection),
  ];

  @override
  Future<Map<String, dynamic>> runCommand(
    String database,
    Map<String, dynamic> command,
  ) async => {
    'ok': 1,
    'cursor': {
      'id': 0,
      'firstBatch': [
        {
          'storageStats': {
            'count': command['aggregate'] == 'users' ? 2 : 5,
            'storageSize': 4096,
          },
        },
      ],
    },
  };

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('loads collections and their sizes; selection and forget', () async {
    final tab = CollectionsTab(connectionId: 'c', database: 'shop');
    await tab.refresh(_FakeDriver());
    expect(tab.loaded, isTrue);
    expect([for (final c in tab.collections) c.name], ['orders', 'users']);
    expect(tab.stats['users']!.documents, 2);
    expect(tab.stats['orders']!.documents, 5);

    tab.toggleAll(['orders', 'users']);
    expect(tab.selected, {'orders', 'users'});
    tab.toggleAll(['orders', 'users']);
    expect(tab.selected, isEmpty);
    tab
      ..toggle('users', true)
      ..toggle('orders', true)
      ..forget(['users']);
    expect([for (final c in tab.collections) c.name], ['orders']);
    expect(tab.selected, {'orders'});
    expect(tab.stats.containsKey('users'), isFalse);
    tab.dispose();
  });
}
