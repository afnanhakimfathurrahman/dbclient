import 'package:db_client/features/editor/sql_params_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<SqlParamsChoice?> open(
    WidgetTester tester,
    Map<String, String> remembered,
  ) => showSqlParamsDialog(
    tester.element(find.byType(Scaffold)),
    names: ['id', '1'],
    remembered: remembered,
  );

  testWidgets('prefills remembered values and returns the entered ones', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final remembered = {'id': '7'};
    final result = open(tester, remembered);
    await tester.pumpAndSettle();

    expect(find.text(':id'), findsOneWidget);
    expect(find.text('? #1'), findsOneWidget);
    expect(find.text('7'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, "'x'");
    await tester.tap(find.text('Run'));
    await tester.pumpAndSettle();

    expect((await result)?.values, {'id': '7', '1': "'x'"});
    expect(remembered['1'], "'x'");
  });

  testWidgets('Run as is returns no values; Cancel returns null', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    var result = open(tester, {});
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run as is'));
    await tester.pumpAndSettle();
    final asIs = await result;
    expect(asIs, isNotNull);
    expect(asIs!.values, isNull);

    result = open(tester, {});
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });
}
