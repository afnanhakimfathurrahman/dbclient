import 'package:db_client/features/shell/terms_dialog.dart';
import 'package:db_client/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<SharedPreferences> _pump(
  WidgetTester tester,
  Map<String, Object> prefs,
) async {
  SharedPreferences.setMockInitialValues(prefs);
  final instance = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [sharedPreferencesProvider.overrideWithValue(instance)],
      child: const MaterialApp(home: TermsGate(child: Text('home'))),
    ),
  );
  await tester.pumpAndSettle();
  return instance;
}

void main() {
  testWidgets('asks to accept the terms on first use', (tester) async {
    final prefs = await _pump(tester, {});
    expect(find.text('Terms of Use & Privacy'), findsOneWidget);

    // Can't be dismissed without choosing.
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('Terms of Use & Privacy'), findsOneWidget);

    await tester.tap(find.text('I agree'));
    await tester.pumpAndSettle();
    expect(find.text('Terms of Use & Privacy'), findsNothing);
    expect(prefs.getInt('terms.acceptedVersion'), termsVersion);
  });

  testWidgets('does not ask again once accepted', (tester) async {
    await _pump(tester, {'terms.acceptedVersion': termsVersion});
    expect(find.text('home'), findsOneWidget);
    expect(find.text('Terms of Use & Privacy'), findsNothing);
  });

  testWidgets('asks again when the terms change', (tester) async {
    await _pump(tester, {'terms.acceptedVersion': termsVersion - 1});
    expect(find.text('I agree'), findsOneWidget);
  });
}
