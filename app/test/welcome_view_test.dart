import 'dart:convert';

import 'package:db_client/drivers/driver.dart';
import 'package:db_client/features/editor/welcome_view.dart';
import 'package:db_client/state/providers.dart';
import 'package:db_client/state/recents.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _config = ConnectionConfig(
  id: 'c1',
  name: 'A production database with a rather long name',
  engine: DatabaseEngine.postgres,
  host: 'localhost',
  port: 5432,
  database: 'app',
  username: 'me',
  tlsMode: TlsMode.disable,
  color: 0xFFF14C4C,
  savePassword: true,
);

Future<void> _pump(
  WidgetTester tester, {
  required Size size,
  required List<ConnectionConfig> connections,
  Map<String, Object> prefs = const {},
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final sharedPrefs = await SharedPreferences.getInstance();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(sharedPrefs),
        connectionsProvider.overrideWith((ref) => Stream.value(connections)),
      ],
      child: const MaterialApp(home: Scaffold(body: WelcomeView())),
    ),
  );
  await tester.pump();
}

void main() {
  for (final size in [const Size(1200, 900), const Size(380, 800)]) {
    testWidgets('lists recents without overflow at ${size.width}', (
      tester,
    ) async {
      await _pump(
        tester,
        size: size,
        connections: [_config],
        prefs: {
          'recents.connections': ['c1'],
          'recents.scripts': jsonEncode([
            {
              'name': 'a_very_long_report_file_name_for_testing.sql',
              'connectionId': 'c1',
              'path': '/tmp/reports/a_very_long_report_file_name.sql',
            },
            {'name': 'Daily totals', 'connectionId': 'c1', 'queryId': 3},
          ]),
        },
      );
      expect(tester.takeException(), isNull);
      expect(find.text('RECENT CONNECTIONS'), findsOneWidget);
      // The connection row, and the saved query's detail.
      expect(find.text(_config.name), findsNWidgets(2));
      expect(find.text('Daily totals'), findsOneWidget);
      expect(find.text('All shortcuts…'), findsOneWidget);
    });
  }

  testWidgets('first run offers adding or importing connections', (
    tester,
  ) async {
    await _pump(tester, size: const Size(1200, 900), connections: const []);
    expect(find.text('Add Connection'), findsOneWidget);
    expect(find.text('Import Connections'), findsOneWidget);
    expect(find.text('New SQL Query'), findsNothing);
    expect(find.text('All shortcuts…'), findsNothing);
  });

  test('recent scripts move to the front and drop bad entries', () async {
    SharedPreferences.setMockInitialValues({
      'recents.scripts': jsonEncode([
        {'name': 'broken'},
        {'name': 'a.sql', 'connectionId': 'c1', 'path': '/a.sql'},
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);
    final recents = container.read(recentsProvider);
    expect(recents.scripts.map((s) => s.name), ['a.sql']);

    container.read(recentsProvider.notifier)
      ..touchConnection('c1')
      ..touchConnection('c2')
      ..touchConnection('c1');
    expect(container.read(recentsProvider).connectionIds, ['c1', 'c2']);
  });
}
