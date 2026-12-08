import 'package:db_client/drivers/driver.dart';
import 'package:db_client/features/editor/object_link.dart';
import 'package:db_client/features/editor/sql_completion.dart';
import 'package:db_client/features/editor/workspace.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';

class _Catalog implements SqlCatalog {
  _Catalog(this.bySchema);

  final Map<String, List<String>> bySchema;

  @override
  String? get defaultSchema => 'public';

  @override
  List<String>? schemas() => bySchema.keys.toList();

  @override
  List<DbObject>? objects(String schema) => bySchema[schema]
      ?.map((n) => DbObject(schema: schema, name: n, kind: DbObjectKind.table))
      .toList();

  @override
  List<ColumnInfo>? columns(String schema, String table) => null;
}

List<String>? _names(String line, int offset) =>
    namePartsAt(line, offset)?.map((p) => p.name).toList();

void main() {
  group('namePartsAt', () {
    const line = 'select * from public."Order Items" o join users u';

    test('finds a name and its qualifiers up to the clicked part', () {
      expect(_names(line, line.indexOf('Order')), ['public', 'Order Items']);
      expect(_names(line, line.indexOf('public') + 2), ['public']);
      expect(_names(line, line.indexOf('users')), ['users']);
      // Just past the last letter.
      expect(_names(line, line.length), ['u']);
    });

    test('ignores strings, comments and punctuation', () {
      const s = "select 'users' from t -- users";
      expect(namePartsAt(s, s.indexOf('users') + 1), isNull);
      expect(namePartsAt(s, s.lastIndexOf('users') + 1), isNull);
      expect(namePartsAt('a = b', 2), isNull);
    });

    test('marks quoted parts', () {
      final parts = namePartsAt('select * from `Users`', 16)!;
      expect(parts.single, (name: 'Users', quoted: true));
    });
  });

  group('resolveObject', () {
    final catalog = _Catalog({
      'public': ['users', 'Orders'],
      'sales': ['invoices', 'users'],
    });
    DbObject? resolve(String line, int offset) =>
        resolveObject(catalog, namePartsAt(line, offset)!);

    test('looks unqualified names up in the default schema first', () {
      final o = resolve('from users', 6)!;
      expect((o.schema, o.name), ('public', 'users'));
    });

    test('falls back to a single match in another schema', () {
      final o = resolve('from invoices', 6)!;
      expect((o.schema, o.name), ('sales', 'invoices'));
    });

    test('uses the schema qualifier', () {
      final o = resolve('from sales.users', 12)!;
      expect((o.schema, o.name), ('sales', 'users'));
    });

    test('unquoted names ignore case, quoted ones do not', () {
      expect(resolve('from ORDERS', 6)?.name, 'Orders');
      expect(resolve('from "orders"', 6), isNull);
      expect(resolve('from "Orders"', 6)?.name, 'Orders');
    });

    test('returns null for unknown names', () {
      expect(resolve('from nothing', 6), isNull);
    });
  });

  group('SqlEditor links', () {
    late List<DbObject> opened;
    // re_editor uses long-press menus on phones.
    final desktop = TargetPlatformVariant.only(TargetPlatform.windows);

    Future<void> pump(WidgetTester tester) async {
      opened = [];
      final controller = CodeLineEditingController.fromText(
        List.filled(20, 'users').join(' '),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SqlEditor(
              controller: controller,
              objectAt: (line, offset) async {
                final parts = namePartsAt(line, offset);
                return parts?.last.name == 'users'
                    ? const DbObject(
                        schema: 'public',
                        name: 'users',
                        kind: DbObjectKind.table,
                      )
                    : null;
              },
              onOpenObject: opened.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Offset onText(WidgetTester tester) =>
        tester.getTopLeft(find.byType(CodeEditor)) + const Offset(200, 10);

    testWidgets('right-click offers to open the table', variant: desktop, (
      tester,
    ) async {
      await pump(tester);
      await tester.tapAt(
        onText(tester),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Open table users'));
      await tester.pumpAndSettle();
      expect(opened.single.name, 'users');
    });

    testWidgets('Ctrl+click opens the table', variant: desktop, (tester) async {
      await pump(tester);
      await tester.tapAt(onText(tester));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(onText(tester) + const Offset(30, 0));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(opened.single.name, 'users');
    });

    testWidgets('Ctrl+hover shows the name as a link', variant: desktop, (
      tester,
    ) async {
      await pump(tester);
      final linkCursor = find.byWidgetPredicate(
        (w) => w is MouseRegion && w.cursor == SystemMouseCursors.click,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: onText(tester));
      await mouse.moveTo(onText(tester) + const Offset(5, 0));
      await tester.pumpAndSettle();
      expect(linkCursor, findsNothing);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(linkCursor, findsOneWidget);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(linkCursor, findsNothing);
      expect(opened, isEmpty);
    });
  });

  testWidgets(
    'hardware arrow keys move the cursor on phones',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      final controller = CodeLineEditingController.fromText('select 1\nfrom t');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          // Read-only: re_editor never cancels its mobile cursor-blink timer.
          home: Scaffold(
            body: SqlEditor(controller: controller, readOnly: true),
          ),
        ),
      );
      await tester.tap(find.byType(CodeEditor));
      await tester.pumpAndSettle();
      controller.selection = const CodeLineSelection.collapsed(
        index: 0,
        offset: 0,
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(controller.selection.extentIndex, 1);
      expect(controller.selection.extentOffset, 1);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(controller.selection.isCollapsed, isFalse);
    },
  );
}
