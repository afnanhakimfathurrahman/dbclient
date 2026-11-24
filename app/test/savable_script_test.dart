import 'package:db_client/state/workspace_tabs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';

void main() {
  late EditorTab tab;
  var notified = 0;

  setUp(() {
    tab = EditorTab(title: 'Script-1', connectionId: 'c', initialText: 'x');
    notified = 0;
    tab.addListener(() => notified++);
  });

  tearDown(() => tab.dispose());

  test('unsaved tabs use their untitled name without a marker', () {
    tab.controller.text = 'select 1';
    expect(tab.isSaved, isFalse);
    expect(tab.modified, isTrue);
    expect(tab.title, 'Script-1');
  });

  test('edits after a save mark the title once', () {
    tab.markSaved(name: 'Users', queryId: 7);
    expect(tab.title, 'Users');
    expect(tab.modified, isFalse);
    notified = 0;

    tab.controller.text = 'select 1';
    tab.controller.text = 'select 2';
    expect(tab.modified, isTrue);
    expect(tab.title, 'Users •');
    expect(notified, 1);

    tab.markSaved(name: 'Users', queryId: 7);
    expect(tab.title, 'Users');
  });

  test('moving the cursor is not an edit', () {
    tab.markSaved(name: 'q.sql', path: '/tmp/q.sql');
    tab.controller.selection = const CodeLineSelection.collapsed(
      index: 0,
      offset: 1,
    );
    expect(tab.modified, isFalse);
    expect(tab.filePath, '/tmp/q.sql');
  });

  test('rename keeps the saved target', () {
    tab.markSaved(name: 'Old', queryId: 3);
    tab.rename('New');
    expect(tab.title, 'New');
    expect(tab.savedQueryId, 3);
  });
}
