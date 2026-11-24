import 'package:db_client/drivers/driver.dart';
import 'package:db_client/features/sessions/sessions_view.dart';
import 'package:db_client/state/providers.dart';
import 'package:db_client/state/workspace_tabs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Session 20 waits for a row lock session 10 holds; 30 is this app.
class _Driver implements SqlDriver {
  final killed = <(String, bool)>[];

  @override
  Set<SqlFeature> get features => SqlFeature.values.toSet();

  @override
  Future<List<SessionInfo>> listSessions() async => [
    for (final s in const [
      SessionInfo(
        id: '10',
        user: 'alice',
        state: 'idle in transaction',
        query: 'UPDATE accounts SET balance = 0 WHERE id = 1',
      ),
      SessionInfo(
        id: '20',
        user: 'bob',
        state: 'active',
        waitingOn: 'Lock: transactionid',
        query: 'UPDATE accounts SET balance = 5 WHERE id = 1',
        blockedBy: ['10'],
      ),
      SessionInfo(id: '30', user: 'me', state: 'active', own: true),
    ])
      if (!killed.any((k) => k.$1 == s.id && !k.$2)) s,
  ];

  @override
  Future<List<LockInfo>> listLocks() async => const [
    LockInfo(
      sessionId: '10',
      type: 'transactionid',
      mode: 'ExclusiveLock',
      target: 'transaction 42',
      granted: true,
    ),
    LockInfo(
      sessionId: '20',
      type: 'transactionid',
      mode: 'ShareLock',
      target: 'transaction 42',
      granted: false,
    ),
  ];

  @override
  Future<void> killSession(String id, {bool queryOnly = false}) async =>
      killed.add((id, queryOnly));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('shows who blocks whom and kills the blocker', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final driver = _Driver();
    final tab = SessionsTab(connectionId: 'c');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sqlDriverProvider('c').overrideWithValue(driver)],
        child: MaterialApp(
          home: Scaffold(body: SessionsView(tab: tab)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('3 sessions'), findsOneWidget);
    expect(find.text('1 waiting on locks'), findsOneWidget);
    expect(find.text('1 blocking'), findsOneWidget);
    expect(find.text('30 (this app)'), findsOneWidget);

    // The waiting session's details offer to kill its blocker.
    await tester.tap(find.text('bob'));
    await tester.pumpAndSettle();
    expect(find.text('Waiting for:'), findsOneWidget);
    await tester.tap(find.byTooltip('Kill 10 to release its locks'));
    await tester.pumpAndSettle();
    expect(find.text('Kill session 10?'), findsOneWidget);
    expect(
      find.textContaining('1 waiting session will be able'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Kill'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(driver.killed, [('10', false)]);
    expect(find.text('2 sessions'), findsOneWidget);

    // Locks page lists held and awaited locks.
    await tester.tap(find.text('Locks'));
    await tester.pumpAndSettle();
    expect(find.text('waiting'), findsOneWidget);
    expect(find.text('ShareLock'), findsOneWidget);
  });
}
