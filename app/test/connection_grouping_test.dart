import 'package:db_client/drivers/driver.dart';
import 'package:db_client/features/navigator/navigator_pane.dart';
import 'package:db_client/state/connection_grouping.dart';
import 'package:db_client/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

ConnectionConfig _config(String id, DatabaseEngine engine, int color) =>
    ConnectionConfig(
      id: id,
      name: 'conn-$id',
      engine: engine,
      host: 'localhost',
      port: 1,
      database: 'app',
      username: 'me',
      tlsMode: TlsMode.disable,
      color: color,
      savePassword: true,
    );

/// Without the real notifier's dispose hook, which reads state.
class _Sessions extends SessionsNotifier {
  @override
  Map<String, Session> build() => const {};
}

final _connections = [
  _config('a', DatabaseEngine.postgres, 0xFFF14C4C), // Production
  _config('b', DatabaseEngine.mongodb, 0xFFF14C4C), // Production
  _config('c', DatabaseEngine.postgres, 0xFF007ACC), // Development
  _config('d', DatabaseEngine.redis, 0xFF123456), // Custom
];

Future<ProviderContainer> _pump(
  WidgetTester tester, {
  Map<String, Object> prefs = const {},
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final sharedPrefs = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(sharedPrefs),
        connectionsProvider.overrideWith((ref) => Stream.value(_connections)),
        sessionsProvider.overrideWith(_Sessions.new),
      ],
      child: const MaterialApp(home: Scaffold(body: NavigatorPane())),
    ),
  );
  await tester.pump();
  return ProviderScope.containerOf(tester.element(find.byType(NavigatorPane)));
}

double _top(WidgetTester tester, String text) =>
    tester.getTopLeft(find.text(text)).dy;

void main() {
  testWidgets('groups by tag in palette order, custom colors last', (
    tester,
  ) async {
    await _pump(tester);
    expect(tester.takeException(), isNull);
    expect(_top(tester, 'Development'), lessThan(_top(tester, 'Production')));
    expect(_top(tester, 'Production'), lessThan(_top(tester, 'Custom')));
    expect(
      _top(tester, 'Production'),
      lessThan(tester.getTopLeft(_row('a')).dy),
    );
    expect(tester.getTopLeft(_row('b')).dy, lessThan(_top(tester, 'Custom')));
  });

  testWidgets('collapsing a group hides its connections and is saved', (
    tester,
  ) async {
    final container = await _pump(tester);
    await tester.tap(find.text('Production'));
    await tester.pump();
    expect(_row('a'), findsNothing);
    expect(_row('c'), findsOneWidget);
    final prefs = container.read(sharedPreferencesProvider);
    expect(prefs.getStringList('navigator.collapsedGroups'), ['t:Production']);
  });

  testWidgets('groups by database type, and by tag then type', (tester) async {
    final container = await _pump(tester);
    container
        .read(connectionGroupingProvider.notifier)
        .groupBy(ConnectionGroupBy.engine);
    await tester.pump();
    expect(find.text('PostgreSQL'), findsOneWidget);
    expect(find.text('MongoDB'), findsOneWidget);
    expect(find.text('Production'), findsNothing);

    container
        .read(connectionGroupingProvider.notifier)
        .groupBy(ConnectionGroupBy.tagThenEngine);
    await tester.pump();
    // PostgreSQL under both Production and Development.
    expect(find.text('PostgreSQL'), findsNWidgets(2));
    expect(find.text('Production'), findsOneWidget);

    container
        .read(connectionGroupingProvider.notifier)
        .groupBy(ConnectionGroupBy.none);
    await tester.pump();
    expect(find.text('Production'), findsNothing);
    expect(_row('d'), findsOneWidget);
  });
}

/// A connection row; its text is the name and the engine.
Finder _row(String id) => find.textContaining('conn-$id', findRichText: true);
