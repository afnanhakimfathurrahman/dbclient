/// One search box for actions, connections, recent scripts and tables.
/// Searches only what is already loaded: it starts no queries.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/engine_style.dart';
import '../../app/theme.dart';
import '../../drivers/driver.dart';
import '../../state/key_bindings.dart';
import '../../state/providers.dart';
import '../../state/recents.dart';
import '../../state/workspace_tabs.dart';
import '../connections/connection_transfer_dialog.dart';
import '../editor/script_files.dart';
import '../editor/welcome_view.dart';
import 'app_menu.dart';

Future<void> showCommandPalette(BuildContext context, WidgetRef ref) async {
  final items = _items(context, ref);
  final chosen = await showDialog<_Item>(
    context: context,
    // Near the top, like most editors' palettes.
    builder: (_) => Align(
      alignment: const Alignment(0, -0.6),
      child: _Palette(items: items),
    ),
  );
  chosen?.run();
}

class _Item {
  const _Item({
    required this.kind,
    required this.title,
    required this.icon,
    required this.run,
    this.subtitle,
    this.iconColor,
    this.keys,
  });

  final String kind;
  final String title;
  final String? subtitle;
  final IconData icon;
  final Color? iconColor;
  final String? keys;
  final VoidCallback run;
}

List<_Item> _items(BuildContext context, WidgetRef ref) {
  final keys = ref.read(keyBindingsProvider);
  final connections = ref.read(connectionsProvider).value ?? const [];
  final byId = {for (final c in connections) c.id: c};
  final sessions = ref.read(sessionsProvider);
  final recents = ref.read(recentsProvider);
  return [
    for (final (_, actions) in appMenus(context, ref))
      for (final a in actions)
        _Item(
          kind: 'Action',
          title: a.label.replaceAll('…', ''),
          icon: a.icon,
          keys: a.shortcut == null ? null : keys.label(a.shortcut!),
          run: a.onPressed,
        ),
    _Item(
      kind: 'Action',
      title: 'Import Connections',
      icon: Icons.download_rounded,
      run: () => importConnections(context, ref),
    ),
    _Item(
      kind: 'Action',
      title: 'Export Connections',
      icon: Icons.upload_rounded,
      run: () => exportConnections(context, ref),
    ),
    for (final c in connections)
      _Item(
        kind: 'Connection',
        title: c.name,
        subtitle: [
          c.engine.label,
          ?connectionColorLabels[c.color],
          if (sessions[c.id]?.status == SessionStatus.connected) 'connected',
        ].join(' · '),
        icon: c.engine.icon,
        iconColor: Color(c.color),
        run: () => openConnectionTab(context, ref, c),
      ),
    for (final s in recents.scripts)
      _Item(
        kind: s.isFile ? 'File' : 'Query',
        title: s.name,
        subtitle: byId[s.connectionId]?.name,
        icon: s.isFile
            ? Icons.description_outlined
            : Icons.bookmark_outline_rounded,
        run: () => openRecentScript(context, ref, s),
      ),
    ..._tables(ref, connections),
  ];
}

/// Tables and views of connected SQL connections whose lists are loaded.
Iterable<_Item> _tables(
  WidgetRef ref,
  List<ConnectionConfig> connections,
) sync* {
  final sessions = ref.read(sessionsProvider);
  for (final c in connections) {
    if (c.engine.family != EngineFamily.relational ||
        sessions[c.id]?.status != SessionStatus.connected ||
        !ref.exists(schemasProvider(c.id))) {
      continue;
    }
    final schemas = ref.read(schemasProvider(c.id)).value ?? const [];
    for (final schema in schemas) {
      final key = (c.id, schema);
      if (!ref.exists(objectsProvider(key))) continue;
      for (final o in ref.read(objectsProvider(key)).value ?? const []) {
        yield _Item(
          kind: o.kind.label,
          title: o.name,
          subtitle: '${c.name} · $schema',
          icon: o.kind.isTable ? Icons.table_chart_outlined : Icons.visibility,
          iconColor: Color(c.color),
          run: () =>
              ref.read(workspaceTabsProvider.notifier).openInspector(c.id, o),
        );
      }
    }
  }
}

/// Higher for better matches of [query] in [text]: prefix, word start,
/// substring, then letters in order; null for no match.
int? _score(String text, String query) {
  if (query.isEmpty) return 0;
  final t = text.toLowerCase();
  if (t.startsWith(query)) return 400 - t.length;
  final at = t.indexOf(query);
  if (at > 0) {
    final wordStart = !RegExp(r'[a-z0-9]').hasMatch(t[at - 1]);
    return (wordStart ? 300 : 200) - t.length;
  }
  var i = 0;
  for (final ch in t.split('')) {
    if (i < query.length && ch == query[i]) i++;
  }
  return i == query.length ? 100 - t.length : null;
}

class _Palette extends StatefulWidget {
  const _Palette({required this.items});

  final List<_Item> items;

  @override
  State<_Palette> createState() => _PaletteState();
}

class _PaletteState extends State<_Palette> {
  static const _maxShown = 60;
  final _scroll = ScrollController();
  List<_Item> _matches = const [];
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _search('');
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _search(String text) {
    final query = text.trim().toLowerCase();
    final scored = <(int, int, _Item)>[];
    for (final (i, item) in widget.items.indexed) {
      // With no query, actions and connections only; tables need a search.
      if (query.isEmpty && item.kind != 'Action' && item.kind != 'Connection') {
        continue;
      }
      final score = _score(item.title, query);
      if (score != null) scored.add((score, i, item));
    }
    // Best first; ties keep the list's order.
    scored.sort((a, b) => b.$1 != a.$1 ? b.$1 - a.$1 : a.$2 - b.$2);
    setState(() {
      _matches = [for (final s in scored.take(_maxShown)) s.$3];
      _index = 0;
    });
  }

  void _move(int delta) {
    if (_matches.isEmpty) return;
    setState(() => _index = (_index + delta) % _matches.length);
    // Rows are a fixed height, so the selected one can be scrolled to.
    const rowHeight = 48.0;
    final top = _index * rowHeight;
    if (!_scroll.hasClients) return;
    final view = _scroll.position.viewportDimension;
    if (top < _scroll.offset) {
      _scroll.jumpTo(top);
    } else if (top + rowHeight > _scroll.offset + view) {
      _scroll.jumpTo(top + rowHeight - view);
    }
  }

  void _choose([int? index]) {
    final i = index ?? _index;
    if (i < _matches.length) Navigator.of(context).pop(_matches[i]);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    return Material(
      color: scheme.surfaceContainerHigh,
      elevation: 8,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: size.width < 600 ? size.width - 24 : 560,
          maxHeight: size.height * 0.6,
        ),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1),
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                autofocus: true,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search, size: 18),
                  hintText: 'Search actions, connections, tables, files…',
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(vertical: 14),
                ),
                onChanged: _search,
                onSubmitted: (_) => _choose(),
              ),
              const Divider(height: 1),
              if (_matches.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(
                    'No matches',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    controller: _scroll,
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: _matches.length,
                    itemExtent: 48,
                    itemBuilder: (context, i) => _row(_matches[i], i, scheme),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(_Item item, int i, ColorScheme scheme) {
    final selected = i == _index;
    return InkWell(
      onTap: () => _choose(i),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        color: selected ? scheme.primary.withValues(alpha: 0.12) : null,
        child: Row(
          children: [
            Icon(
              item.icon,
              size: 17,
              color: item.iconColor ?? scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  if (item.subtitle case final s? when s.isNotEmpty)
                    Text(
                      s,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            if (item.keys != null) ...[
              Text(
                item.keys!,
                style: monoBadgeStyle.copyWith(
                  fontSize: 10.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 10),
            ],
            Text(
              item.kind,
              style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
