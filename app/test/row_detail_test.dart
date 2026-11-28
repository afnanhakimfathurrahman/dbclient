import 'package:db_client/features/results/row_detail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows a row and steps to the next', (tester) async {
    final rows = [
      ['1', 'Ada', null],
      ['2', 'Grace', 'grace@example.com'],
    ];
    final copied = <String>[];
    int? followed;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RowDetail(
            columns: const [
              ('id', 'int4'),
              ('name', 'text'),
              ('email', 'text'),
            ],
            rowCount: rows.length,
            initialRow: 0,
            valueAt: (r, c) => rows[r][c],
            onCopy: copied.add,
            onRowChanged: (r) => followed = r,
          ),
        ),
      ),
    );
    expect(find.text('Row 1 of 2'), findsOneWidget);
    expect(find.text('Ada'), findsOneWidget);
    expect(find.text('NULL'), findsOneWidget);

    await tester.tap(find.byTooltip('Next row'));
    await tester.pump();
    expect(find.text('Row 2 of 2'), findsOneWidget);
    expect(find.text('grace@example.com'), findsOneWidget);
    expect(followed, 1);

    await tester.tap(find.byTooltip('Copy row'));
    expect(copied.single, 'id: 2\nname: Grace\nemail: grace@example.com');
  });
}
