import 'package:db_client/features/editor/format_code.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';

String _upper(String s) => s.toUpperCase();

void main() {
  test('formats everything when nothing is selected', () {
    final c = CodeLineEditingController.fromText('select 1\n');
    formatCode(c, _upper);
    expect(c.text, 'SELECT 1\n');
  });

  test('leaves the selection alone when nothing changes', () {
    final c = CodeLineEditingController.fromText('SELECT 1');
    c.selection = const CodeLineSelection.collapsed(index: 0, offset: 3);
    formatCode(c, _upper);
    expect(c.selection.isCollapsed, isTrue);
    expect(c.selection.extentOffset, 3);
  });

  test('keeps the whitespace around a selection', () {
    final c = CodeLineEditingController.fromText('where x = 1 and y = 2');
    c.selection = const CodeLineSelection(
      baseIndex: 0,
      baseOffset: 5,
      extentIndex: 0,
      extentOffset: 12,
    );
    // Formatters end their output with a line break.
    formatCode(c, (s) => '${s.toUpperCase()}\n');
    expect(c.text, 'where X = 1 and y = 2');
  });
}
