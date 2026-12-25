import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../drivers/document.dart';
import '../../drivers/driver.dart';
import '../../drivers/mongodb/collection_admin.dart';
import '../../state/providers.dart';
import '../../state/workspace_tabs.dart';
import '../connections/connection_dialog.dart';
import '../navigator/create_dialogs.dart';
import 'drop_collections_dialog.dart';

/// A MongoDB database's collections with their sizes, like Compass's
/// Collections page: open one, create one, or select and drop them.
class CollectionsView extends ConsumerStatefulWidget {
  const CollectionsView({super.key, required this.tab});

  final CollectionsTab tab;

  @override
  ConsumerState<CollectionsView> createState() => _CollectionsViewState();
}

class _CollectionsViewState extends ConsumerState<CollectionsView> {
  final _filter = TextEditingController();

  CollectionsTab get tab => widget.tab;

  @override
  void initState() {
    super.initState();
    if (!tab.loaded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refresh();
      });
    }
  }

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  ConnectionConfig? get _config =>
      (ref.read(connectionsProvider).value ?? const [])
          .where((c) => c.id == tab.connectionId)
          .firstOrNull;

  Future<DocumentDriver?> _driver() async {
    final connected = ref.read(documentDriverProvider(tab.connectionId));
    if (connected != null) return connected;
    final config = _config;
    if (config == null) return null;
    final driver = await connectWithPrompt(context, ref, config);
    return driver is DocumentDriver ? driver : null;
  }

  Future<void> _refresh() async {
    final driver = await _driver();
    if (driver != null) await tab.refresh(driver);
  }

  Future<void> _drop(List<String> names) async {
    final config = _config;
    if (config == null) return;
    await dropCollectionsWithConfirm(
      context,
      ref,
      config: config,
      database: tab.database,
      names: names,
    );
  }

  Future<void> _create() async {
    final driver = await _driver();
    if (driver == null || !mounted) return;
    final created = await showCreateCollectionDialog(
      context,
      database: tab.database,
      onCreate: (database, collection) async {
        await driver.createCollection(database, collection);
        invalidateMetadata(ref, tab.connectionId);
      },
    );
    if (created == true) await tab.refresh(driver);
  }

  void _open(CollectionInfo info) => ref
      .read(workspaceTabsProvider.notifier)
      .openCollection(tab.connectionId, tab.database, info);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: tab,
      builder: (context, _) {
        final query = _filter.text.trim().toLowerCase();
        final visible = [
          for (final c in tab.collections)
            if (query.isEmpty || c.name.toLowerCase().contains(query)) c,
        ];
        final wide = MediaQuery.sizeOf(context).width >= 700;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _toolbar(),
            const Divider(height: 1),
            if (tab.busy) const LinearProgressIndicator(minHeight: 2),
            Expanded(child: _body(visible, wide)),
          ],
        );
      },
    );
  }

  Widget _toolbar() {
    final scheme = Theme.of(context).colorScheme;
    final selected = tab.selected.length;
    final totalSize = [
      for (final c in tab.collections) tab.stats[c.name]?.storageSize ?? 0,
    ].fold<int>(0, (a, b) => a + b);
    return Container(
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.storage_rounded, size: 18),
              const SizedBox(width: 6),
              Text(
                tab.database,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              Text(
                '${tab.collections.length} collection(s)'
                '${totalSize > 0 ? ' · ${formatBytes(totalSize)}' : ''}',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          SizedBox(
            width: 220,
            height: 34,
            child: TextField(
              controller: _filter,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(fontSize: 13),
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search_rounded, size: 18),
                hintText: 'Filter collections',
                border: OutlineInputBorder(),
                contentPadding: EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh_rounded, size: 20),
            onPressed: tab.busy ? null : _refresh,
          ),
          OutlinedButton.icon(
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('Create collection'),
            onPressed: _create,
          ),
          if (selected > 0)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              label: Text('Drop $selected selected'),
              onPressed: () => _drop([
                for (final c in tab.collections)
                  if (tab.selected.contains(c.name)) c.name,
              ]),
            ),
        ],
      ),
    );
  }

  Widget _body(List<CollectionInfo> visible, bool wide) {
    final scheme = Theme.of(context).colorScheme;
    if (tab.error case final error? when tab.collections.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            error is DriverException ? error.message : '$error',
            style: TextStyle(color: scheme.error),
          ),
        ),
      );
    }
    if (!tab.loaded) return const SizedBox.shrink();
    if (visible.isEmpty) {
      return Center(
        child: Text(
          tab.collections.isEmpty ? 'No collections' : 'No matches',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    final names = [for (final c in visible) c.name];
    final all = names.every(tab.selected.contains);
    final some = names.any(tab.selected.contains);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Row(
          header: true,
          wide: wide,
          checkbox: Checkbox(
            tristate: true,
            value: all ? true : (some ? null : false),
            onChanged: (_) => tab.toggleAll(names),
          ),
          name: 'Collection name',
          cells: const ['Documents', 'Avg. size', 'Storage size', 'Indexes'],
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.separated(
            itemCount: visible.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final info = visible[i];
              final stats = tab.stats[info.name];
              final cells = [
                formatCount(stats?.documents),
                formatBytes(stats?.averageSize),
                formatBytes(stats?.storageSize),
                if (stats?.indexes case final indexes?)
                  '$indexes · ${formatBytes(stats?.indexSize)}'
                else
                  '—',
              ];
              return _Row(
                wide: wide,
                selected: tab.selected.contains(info.name),
                checkbox: Checkbox(
                  value: tab.selected.contains(info.name),
                  onChanged: (on) => tab.toggle(info.name, on ?? false),
                ),
                icon: info.kind == CollectionKind.view
                    ? Icons.visibility_rounded
                    : Icons.folder_copy_outlined,
                name: info.name,
                kind: info.kind == CollectionKind.collection
                    ? null
                    : info.kind.label,
                cells: info.kind == CollectionKind.view
                    ? const ['—', '—', '—', '—']
                    : cells,
                onOpen: () => _open(info),
                onDrop: () => _drop([info.name]),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// A row of the collections table: checkbox, name, sizes, drop button.
/// Narrow screens show the sizes under the name.
class _Row extends StatelessWidget {
  const _Row({
    required this.wide,
    required this.checkbox,
    required this.name,
    required this.cells,
    this.header = false,
    this.selected = false,
    this.icon,
    this.kind,
    this.onOpen,
    this.onDrop,
  });

  final bool wide;
  final bool header;
  final bool selected;
  final Widget checkbox;
  final IconData? icon;
  final String name;
  final String? kind;
  final List<String> cells;
  final VoidCallback? onOpen;
  final VoidCallback? onDrop;

  static const _labels = ['Documents', 'Avg. size', 'Storage size', 'Indexes'];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, color: scheme.onSurfaceVariant);
    final headerStyle = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: scheme.onSurfaceVariant,
    );
    final title = Row(
      children: [
        if (icon != null) ...[
          Icon(icon, size: 16, color: const Color(0xFF10B981)),
          const SizedBox(width: 8),
        ],
        Flexible(
          child: Text(
            name,
            overflow: TextOverflow.ellipsis,
            style: header
                ? headerStyle
                : TextStyle(fontWeight: FontWeight.w600, color: scheme.primary),
          ),
        ),
        if (kind != null) ...[
          const SizedBox(width: 6),
          Text(kind!.toLowerCase(), style: muted),
        ],
      ],
    );
    final drop = header
        ? const SizedBox(width: 40)
        : IconButton(
            tooltip: 'Drop collection',
            icon: Icon(
              Icons.delete_outline_rounded,
              size: 19,
              color: scheme.error,
            ),
            onPressed: onDrop,
          );
    final Widget content;
    if (wide) {
      content = Row(
        children: [
          Expanded(flex: 3, child: title),
          for (final cell in cells)
            Expanded(
              child: Text(
                cell,
                textAlign: TextAlign.right,
                style: header ? headerStyle : const TextStyle(fontSize: 13),
              ),
            ),
          const SizedBox(width: 8),
        ],
      );
    } else if (header) {
      content = title;
    } else {
      content = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          title,
          const SizedBox(height: 2),
          Text(
            [
              for (final (i, cell) in cells.indexed)
                if (cell != '—') '${_labels[i]}: $cell',
            ].join(' · '),
            style: muted,
          ),
        ],
      );
    }
    return Material(
      color: selected
          ? scheme.primaryContainer.withValues(alpha: 0.35)
          : header
          ? scheme.surfaceContainerLowest
          : Colors.transparent,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(
            children: [
              checkbox,
              Expanded(child: content),
              drop,
            ],
          ),
        ),
      ),
    );
  }
}
