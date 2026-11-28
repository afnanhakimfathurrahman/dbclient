/// Saving and opening query editor tabs (SQL and MongoDB): as named queries
/// in the app's database, or as files.
library;

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart' as share;

import '../../app/theme.dart';
import '../../data/repositories.dart';
import '../../state/key_bindings.dart';
import '../../state/providers.dart';
import '../../state/recents.dart';
import '../../state/workspace_tabs.dart';
import '../connections/connection_dialog.dart';

class _SaveIntent extends Intent {
  const _SaveIntent();
}

class _OpenIntent extends Intent {
  const _OpenIntent();
}

/// The Save shortcut saves [tab] and Open file opens a file, while focus is
/// in [child].
class ScriptShortcuts extends ConsumerWidget {
  const ScriptShortcuts({super.key, required this.tab, required this.child});

  final SavableScript tab;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Actions(
      actions: {
        _SaveIntent: CallbackAction<_SaveIntent>(
          onInvoke: (_) => saveScript(context, ref, tab),
        ),
        _OpenIntent: CallbackAction<_OpenIntent>(
          onInvoke: (_) => openScriptFile(context, ref, tab),
        ),
      },
      child: Shortcuts(
        shortcuts: ref.watch(keyBindingsProvider).intents(const {
          AppShortcut.save: _SaveIntent(),
          AppShortcut.openFile: _OpenIntent(),
        }),
        child: child,
      ),
    );
  }
}

/// Toolbar buttons: Save, and a menu with the other save and open actions.
class ScriptMenu extends ConsumerWidget {
  const ScriptMenu({super.key, required this.tab});

  final SavableScript tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keys = ref.watch(keyBindingsProvider);
    final saveKey = keys.label(AppShortcut.save);
    final mobile = Platform.isAndroid || Platform.isIOS;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: tab.filePath != null
              ? 'Save to ${p.basename(tab.filePath!)} ($saveKey)'
              : 'Save query ($saveKey)',
          icon: Icon(
            tab.modified || !tab.isSaved
                ? Icons.save_outlined
                : Icons.save_rounded,
            size: 18,
          ),
          onPressed: () => saveScript(context, ref, tab),
        ),
        IconButton(
          tooltip: 'Saved queries',
          icon: const Icon(Icons.bookmarks_outlined, size: 18),
          onPressed: () => openSavedQuery(context, ref, tab),
        ),
        PopupMenuButton<void Function()>(
          tooltip: 'More save and open options',
          icon: const Icon(Icons.more_vert_rounded, size: 18),
          onSelected: (action) => action(),
          itemBuilder: (_) => [
            PopupMenuItem(
              value: () => saveScriptAs(context, ref, tab),
              child: const ListTile(
                dense: true,
                leading: Icon(Icons.bookmark_add_outlined, size: 18),
                title: Text('Save as new query…'),
              ),
            ),
            PopupMenuItem(
              value: () => saveScriptToFile(context, ref, tab),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.file_download_outlined, size: 18),
                title: Text(mobile ? 'Share as file…' : 'Save to file…'),
              ),
            ),
            PopupMenuItem(
              value: () => openScriptFile(context, ref, tab),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.file_open_outlined, size: 18),
                title: const Text('Open file…'),
                trailing: mobile
                    ? null
                    : Text(keys.label(AppShortcut.openFile)),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

void _snack(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

/// Saves [tab] where it was saved before (its file or saved query), or as
/// a new named query.
Future<void> saveScript(
  BuildContext context,
  WidgetRef ref,
  SavableScript tab,
) async {
  final path = tab.filePath;
  if (path != null) {
    try {
      await File(path).writeAsString(tab.controller.text);
      tab.markSaved(name: tab.name, path: path);
      _remember(ref, tab);
    } on FileSystemException catch (e) {
      if (context.mounted) _snack(context, 'Could not save: ${e.message}');
    }
    return;
  }
  final id = tab.savedQueryId;
  if (id == null) return saveScriptAs(context, ref, tab);
  final saved = await ref
      .read(savedQueryRepositoryProvider)
      .save(
        id: id,
        connectionId: tab.connectionId,
        name: tab.name,
        body: tab.controller.text,
      );
  tab.markSaved(name: tab.name, queryId: saved);
  _remember(ref, tab);
}

/// Asks for a name and saves [tab] as a new query of its connection.
Future<void> saveScriptAs(
  BuildContext context,
  WidgetRef ref,
  SavableScript tab,
) async {
  final name = await _askName(
    context,
    title: 'Save query',
    initial: tab.isSaved ? tab.name : '',
  );
  if (name == null) return;
  final id = await ref
      .read(savedQueryRepositoryProvider)
      .save(
        connectionId: tab.connectionId,
        name: name,
        body: tab.controller.text,
      );
  tab.markSaved(name: name, queryId: id);
  _remember(ref, tab);
  if (context.mounted) _snack(context, 'Saved "$name"');
}

/// Writes [tab] to a file the user picks; on phones, shares it instead.
Future<void> saveScriptToFile(
  BuildContext context,
  WidgetRef ref,
  SavableScript tab,
) async {
  final ext = tab.fileExtension;
  final base = tab.filePath != null
      ? p.basename(tab.filePath!)
      : '${tab.name}.$ext';
  if (Platform.isAndroid || Platform.isIOS) {
    final box = context.findRenderObject() as RenderBox?;
    final dir = await Directory.systemTemp.createTemp('script');
    try {
      final file = File(p.join(dir.path, base));
      await file.writeAsString(tab.controller.text);
      await share.SharePlus.instance.share(
        share.ShareParams(
          files: [share.XFile(file.path, mimeType: 'text/plain')],
          // Required on iPad to anchor the share popover.
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } finally {
      await dir.delete(recursive: true);
    }
    return;
  }
  final location = await getSaveLocation(
    suggestedName: base,
    acceptedTypeGroups: [
      XTypeGroup(label: ext.toUpperCase(), extensions: [ext]),
    ],
  );
  if (location == null) return;
  var path = location.path;
  if (p.extension(path).isEmpty) path = '$path.$ext';
  try {
    await File(path).writeAsString(tab.controller.text);
  } on FileSystemException catch (e) {
    if (context.mounted) _snack(context, 'Could not save: ${e.message}');
    return;
  }
  tab.markSaved(name: p.basename(path), path: path);
  _remember(ref, tab);
  if (context.mounted) _snack(context, 'Saved to $path');
}

/// Opens a file the user picks in a new tab like [like] (same connection,
/// and database for MongoDB).
Future<void> openScriptFile(
  BuildContext context,
  WidgetRef ref,
  SavableScript like,
) async {
  final ext = like.fileExtension;
  final file = await openFile(
    acceptedTypeGroups: [
      XTypeGroup(label: ext.toUpperCase(), extensions: [ext]),
      const XTypeGroup(label: 'All files'),
    ],
  );
  if (file == null) return;
  final String text;
  try {
    text = await file.readAsString();
  } on Exception catch (e) {
    if (context.mounted) _snack(context, 'Could not open ${file.name}: $e');
    return;
  }
  final tab = _openLike(ref, like, text);
  // Phones hand out copies, so there's no file to save back to.
  final mobile = Platform.isAndroid || Platform.isIOS;
  tab.markSaved(
    name: file.name,
    path: mobile || file.path.isEmpty ? null : file.path,
  );
  _remember(ref, tab);
}

/// Opens a `.sql` file the user picks in a new SQL editor, on the
/// connection [openNewSqlEditor] picks.
Future<void> openSqlFile(BuildContext context, WidgetRef ref) async {
  final file = await openFile(
    acceptedTypeGroups: const [
      XTypeGroup(label: 'SQL', extensions: ['sql']),
      XTypeGroup(label: 'All files'),
    ],
  );
  if (file == null) return;
  final String text;
  try {
    text = await file.readAsString();
  } on Exception catch (e) {
    if (context.mounted) _snack(context, 'Could not open ${file.name}: $e');
    return;
  }
  if (!context.mounted) return;
  final tab = await openNewSqlEditor(context, ref, initialText: text);
  if (tab == null) return;
  final mobile = Platform.isAndroid || Platform.isIOS;
  tab.markSaved(
    name: file.name,
    path: mobile || file.path.isEmpty ? null : file.path,
  );
  _remember(ref, tab);
}

/// Lets the user pick one of the connection's saved queries and opens it,
/// or switches to the tab already editing it.
Future<void> openSavedQuery(
  BuildContext context,
  WidgetRef ref,
  SavableScript like,
) async {
  final query = await showDialog<SavedQuery>(
    context: context,
    builder: (_) => _SavedQueriesDialog(connectionId: like.connectionId),
  );
  if (query == null) return;
  final tabs = ref.read(workspaceTabsProvider);
  for (final t in tabs.tabs) {
    if (t is SavableScript && t.savedQueryId == query.id) {
      ref.read(workspaceTabsProvider.notifier).activate(t.id);
      return;
    }
  }
  final tab = _openLike(ref, like, query.body)
    ..markSaved(name: query.name, queryId: query.id);
  _remember(ref, tab);
}

/// Reopens a file or saved query from the home page's recent list, on the
/// connection it was used with, or switches to the tab already showing it.
/// Forgets it if the file, query or connection is gone.
Future<void> openRecentScript(
  BuildContext context,
  WidgetRef ref,
  RecentScript recent,
) async {
  final recents = ref.read(recentsProvider.notifier);
  for (final t in ref.read(workspaceTabsProvider).tabs) {
    if (t is SavableScript &&
        (recent.isFile
            ? t.filePath == recent.path
            : t.savedQueryId == recent.queryId)) {
      ref.read(workspaceTabsProvider.notifier).activate(t.id);
      return;
    }
  }
  final String text;
  if (recent.path case final path?) {
    try {
      text = await File(path).readAsString();
    } on FileSystemException {
      recents.removeScript(recent);
      if (context.mounted) _snack(context, '${recent.name} no longer exists');
      return;
    }
  } else {
    final query = await ref
        .read(savedQueryRepositoryProvider)
        .get(recent.queryId!);
    if (query == null) {
      recents.removeScript(recent);
      if (context.mounted) _snack(context, '"${recent.name}" was deleted');
      return;
    }
    text = query.body;
  }
  if (!context.mounted) return;
  final config = (ref.read(connectionsProvider).value ?? const [])
      .where((c) => c.id == recent.connectionId)
      .firstOrNull;
  final SavableScript? tab;
  if (config == null) {
    // The connection was deleted; a file can still open on another one.
    tab = await openNewSqlEditor(context, ref, initialText: text);
  } else if (await connectWithPrompt(context, ref, config) == null) {
    return;
  } else {
    final tabs = ref.read(workspaceTabsProvider.notifier);
    tab = recent.database != null
        ? tabs.openMongoEditor(config.id, recent.database!, initialText: text)
        : tabs.open(config.id, initialText: text);
  }
  if (tab == null) return;
  tab.markSaved(name: recent.name, path: recent.path, queryId: recent.queryId);
  _remember(ref, tab);
}

void _remember(WidgetRef ref, SavableScript tab) =>
    ref.read(recentsProvider.notifier).touchScript(tab);

SavableScript _openLike(WidgetRef ref, SavableScript like, String text) {
  final tabs = ref.read(workspaceTabsProvider.notifier);
  return switch (like) {
    MongoEditorTab() => tabs.openMongoEditor(
      like.connectionId,
      like.database,
      initialText: text,
    ),
    EditorTab() => tabs.open(like.connectionId, initialText: text),
  };
}

Future<String?> _askName(
  BuildContext context, {
  required String title,
  String initial = '',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _NameDialog(title: title, initial: initial),
  );
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.initial});

  final String title;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _controller = TextEditingController(text: widget.initial)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.initial.length,
    );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 360,
        child: TextField(
          controller: _controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Name'),
          onSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ListenableBuilder(
          listenable: _controller,
          builder: (_, _) => FilledButton(
            onPressed: _controller.text.trim().isEmpty ? null : _submit,
            child: const Text('Save'),
          ),
        ),
      ],
    );
  }
}

/// The connection's saved queries; pops the one picked.
class _SavedQueriesDialog extends ConsumerStatefulWidget {
  const _SavedQueriesDialog({required this.connectionId});

  final String connectionId;

  @override
  ConsumerState<_SavedQueriesDialog> createState() =>
      _SavedQueriesDialogState();
}

class _SavedQueriesDialogState extends ConsumerState<_SavedQueriesDialog> {
  String _filter = '';
  late Stream<List<SavedQuery>> _queries = _watch();

  Stream<List<SavedQuery>> _watch() => ref
      .read(savedQueryRepositoryProvider)
      .watch(widget.connectionId, filter: _filter);

  Future<void> _rename(SavedQuery query) async {
    final name = await _askName(
      context,
      title: 'Rename query',
      initial: query.name,
    );
    if (name == null || name == query.name) return;
    await ref.read(savedQueryRepositoryProvider).rename(query.id, name);
    // Keep an open tab's title in step.
    for (final t in ref.read(workspaceTabsProvider).tabs) {
      if (t is SavableScript && t.savedQueryId == query.id) t.rename(name);
    }
  }

  Future<void> _delete(SavedQuery query) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${query.name}"?'),
        content: const Text('Open tabs keep their text.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok ?? false) {
      await ref.read(savedQueryRepositoryProvider).delete(query.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return AlertDialog(
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(
              Icons.bookmarks_outlined,
              size: 18,
              color: scheme.primary,
            ),
          ),
          const SizedBox(width: 10),
          const Text('Saved Queries'),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      content: SizedBox(
        width: 720,
        height: 480,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search, size: 18),
                hintText: 'Search saved queries...',
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
              ),
              onChanged: (v) => setState(() {
                _filter = v.trim();
                _queries = _watch();
              }),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: StreamBuilder<List<SavedQuery>>(
                stream: _queries,
                builder: (context, snapshot) {
                  final queries = snapshot.data;
                  if (queries == null) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (queries.isEmpty) {
                    return Center(
                      child: Text(
                        _filter.isEmpty
                            ? 'No saved queries yet. Save one with '
                                  'the save button or Ctrl+S.'
                            : 'No queries found',
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    );
                  }
                  return ListView.separated(
                    itemCount: queries.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, i) {
                      final q = queries[i];
                      return ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        onTap: () => Navigator.of(context).pop(q),
                        title: Text(
                          q.name,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          q.body.trim(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: monoStyle.copyWith(
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: 'Rename',
                              icon: const Icon(Icons.edit_outlined, size: 16),
                              onPressed: () => _rename(q),
                            ),
                            IconButton(
                              tooltip: 'Delete',
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                size: 16,
                              ),
                              onPressed: () => _delete(q),
                            ),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
