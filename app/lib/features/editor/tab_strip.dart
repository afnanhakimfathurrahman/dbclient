import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../drivers/driver.dart';
import '../../state/providers.dart';
import '../../state/workspace_tabs.dart';

/// The workspace's tabs: a horizontally scrolling strip with arrows to
/// slide it, a tab search once there are many tabs, and close actions for
/// several tabs at once.
class WorkspaceTabStrip extends ConsumerStatefulWidget {
  const WorkspaceTabStrip({super.key, required this.state});

  final WorkspaceTabsState state;

  /// The tab search button appears above this many tabs.
  static const searchThreshold = 5;

  @override
  ConsumerState<WorkspaceTabStrip> createState() => _WorkspaceTabStripState();
}

class _WorkspaceTabStripState extends ConsumerState<WorkspaceTabStrip> {
  final _scroll = ScrollController();
  final _keys = <String, GlobalKey>{};
  bool _canSlideLeft = false;
  bool _canSlideRight = false;

  WorkspaceTabsState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_updateArrows);
    _afterLayout();
  }

  @override
  void didUpdateWidget(WorkspaceTabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state.activeId != state.activeId ||
        oldWidget.state.tabs.length != state.tabs.length) {
      _keys.removeWhere((id, _) => !state.tabs.any((t) => t.id == id));
      _afterLayout();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _afterLayout() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _revealActive();
      _updateArrows();
    });
  }

  /// Scrolls the active tab into view, e.g. after opening or searching.
  void _revealActive() {
    final context = _keys[state.activeId]?.currentContext;
    if (context == null) return;
    Scrollable.ensureVisible(
      context,
      duration: const Duration(milliseconds: 150),
      alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    ).then((_) {
      if (!mounted || !context.mounted) return;
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 150),
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  void _updateArrows() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final left = position.pixels > 0.5;
    final right = position.pixels < position.maxScrollExtent - 0.5;
    if (left != _canSlideLeft || right != _canSlideRight) {
      setState(() {
        _canSlideLeft = left;
        _canSlideRight = right;
      });
    }
  }

  void _slide(int direction) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final target =
        (position.pixels + direction * position.viewportDimension * 0.7).clamp(
          0.0,
          position.maxScrollExtent,
        );
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
    );
  }

  /// A plain mouse wheel scrolls the strip sideways.
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_scroll.hasClients) return;
    final delta = event.scrollDelta;
    if (delta.dx != 0 || delta.dy == 0) return;
    final position = _scroll.position;
    _scroll.jumpTo(
      (position.pixels + delta.dy).clamp(0.0, position.maxScrollExtent),
    );
  }

  WorkspaceTabsNotifier get _notifier =>
      ref.read(workspaceTabsProvider.notifier);

  /// Closes [tabs], asking first about each one with unsaved changes; a
  /// declined tab stays open.
  Future<void> _close(Iterable<WorkspaceTab> tabs) async {
    for (final tab in [...tabs]) {
      if (!mounted) return;
      if (!await _confirmClose(tab)) continue;
      _notifier.close(tab.id);
    }
  }

  Future<void> _closeOthers(WorkspaceTab keep) async {
    _notifier.activate(keep.id);
    await _close(state.tabs.where((t) => t.id != keep.id));
  }

  Future<void> _closeToTheRight(WorkspaceTab tab) async {
    final index = state.tabs.indexOf(tab);
    if (index == -1) return;
    await _close(state.tabs.skip(index + 1));
  }

  Future<bool> _confirmClose(WorkspaceTab tab) async {
    if (tab is InspectorTab && tab.hasUnsavedChanges) {
      if (state.activeId != tab.id) _notifier.activate(tab.id);
      return _confirmCloseUnsaved(
        tab.object.name,
        'Unsaved row edits will be lost.',
      );
    }
    if (tab is SavableScript && tab.isSaved && tab.modified) {
      if (state.activeId != tab.id) _notifier.activate(tab.id);
      return _confirmCloseUnsaved(
        tab.name,
        'Changes since the last save will be lost.',
      );
    }
    return true;
  }

  Future<bool> _confirmCloseUnsaved(String name, String message) async {
    final close = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Close $name?'),
        content: Text(message),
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
            child: const Text('Discard and close'),
          ),
        ],
      ),
    );
    return close ?? false;
  }

  Future<void> _showTabMenu(WorkspaceTab tab, Offset at) async {
    final index = state.tabs.indexOf(tab);
    final action = await showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        PopupMenuItem(value: () => _close([tab]), child: const Text('Close')),
        PopupMenuItem(
          enabled: state.tabs.length > 1,
          value: () => _closeOthers(tab),
          child: const Text('Close others'),
        ),
        PopupMenuItem(
          enabled: index < state.tabs.length - 1,
          value: () => _closeToTheRight(tab),
          child: const Text('Close tabs to the right'),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: () => _close(state.tabs),
          child: const Text('Close all'),
        ),
      ],
    );
    action?.call();
  }

  Future<void> _searchTabs() async {
    final connections = ref.read(connectionsProvider).value ?? const [];
    final id = await showDialog<String>(
      context: context,
      builder: (context) => _TabSearchDialog(
        tabs: state.tabs,
        activeId: state.activeId,
        connections: connections,
      ),
    );
    if (id != null && mounted) _notifier.activate(id);
  }

  @override
  Widget build(BuildContext context) {
    final connections = ref.watch(connectionsProvider).value ?? const [];
    final theme = Theme.of(context);
    final active = state.active;
    final overflowing = _canSlideLeft || _canSlideRight;

    return Container(
      height: 38,
      color: theme.colorScheme.surfaceContainerLow,
      child: Row(
        children: [
          if (overflowing)
            _StripButton(
              icon: Icons.chevron_left_rounded,
              tooltip: 'Scroll tabs left',
              onPressed: _canSlideLeft ? () => _slide(-1) : null,
            ),
          Expanded(
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) {
                // The strip or its tabs changed size.
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => mounted ? _updateArrows() : null,
                );
                return false;
              },
              child: Listener(
                onPointerSignal: _onPointerSignal,
                child: SingleChildScrollView(
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final tab in state.tabs)
                        _TabChip(
                          key: _keys.putIfAbsent(tab.id, GlobalKey.new),
                          tab: tab,
                          active: tab.id == state.activeId,
                          color: connectionColor(connections, tab.connectionId),
                          onTap: () => _notifier.activate(tab.id),
                          onClose: () => _close([tab]),
                          onMenu: (at) => _showTabMenu(tab, at),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (overflowing)
            _StripButton(
              icon: Icons.chevron_right_rounded,
              tooltip: 'Scroll tabs right',
              onPressed: _canSlideRight ? () => _slide(1) : null,
            ),
          if (state.tabs.length > WorkspaceTabStrip.searchThreshold)
            _StripButton(
              icon: Icons.search_rounded,
              tooltip: 'Search tabs (${state.tabs.length} open)',
              onPressed: _searchTabs,
            ),
          PopupMenuButton<VoidCallback>(
            tooltip: 'Tab actions',
            icon: const Icon(Icons.more_vert_rounded, size: 16),
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(visualDensity: VisualDensity.compact),
            onSelected: (action) => action(),
            itemBuilder: (context) => [
              PopupMenuItem(
                enabled: active != null,
                value: () => _close([?active]),
                child: const Text('Close tab'),
              ),
              PopupMenuItem(
                enabled: active != null && state.tabs.length > 1,
                value: () => _closeOthers(active!),
                child: const Text('Close other tabs'),
              ),
              PopupMenuItem(
                value: () => _close(state.tabs),
                child: const Text('Close all tabs'),
              ),
            ],
          ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }
}

/// The color of connection [id], if it's still saved.
Color? connectionColor(List<ConnectionConfig> list, String id) {
  for (final c in list) {
    if (c.id == id) return Color(c.color);
  }
  return null;
}

IconData tabIcon(WorkspaceTab tab) => switch (tab) {
  InspectorTab() => Icons.table_chart_rounded,
  CollectionTab() => Icons.data_object_rounded,
  CollectionsTab() => Icons.storage_rounded,
  MongoEditorTab() => Icons.terminal_rounded,
  RedisTab() => Icons.bolt_rounded,
  SessionsTab() => Icons.monitor_heart_outlined,
  EditorTab() => Icons.terminal_rounded,
};

class _StripButton extends StatelessWidget {
  const _StripButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      iconSize: 18,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(4),
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
      icon: Icon(icon),
      onPressed: onPressed,
    );
  }
}

class _TabChip extends StatelessWidget {
  const _TabChip({
    super.key,
    required this.tab,
    required this.active,
    required this.color,
    required this.onTap,
    required this.onClose,
    required this.onMenu,
  });

  final WorkspaceTab tab;
  final bool active;
  final Color? color;
  final VoidCallback onTap;
  final VoidCallback onClose;

  /// Right-click: the tab's menu at a global position.
  final ValueChanged<Offset> onMenu;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: active ? scheme.surfaceContainer : Colors.transparent,
      child: GestureDetector(
        // Middle-click closes, like browser tabs.
        onTertiaryTapUp: (_) => onClose(),
        onSecondaryTapUp: (details) => onMenu(details.globalPosition),
        child: InkWell(
          onTap: onTap,
          child: Container(
            height: 38,
            padding: const EdgeInsets.only(left: 10, right: 4),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: active
                      ? (color ?? scheme.primary)
                      : Colors.transparent,
                  width: 2.5,
                ),
                right: BorderSide(color: scheme.outlineVariant),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (color != null) ...[
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                ListenableBuilder(
                  listenable: tab,
                  builder: (_, _) => tab.busy
                      ? const SizedBox.square(
                          dimension: 11,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          tabIcon(tab),
                          size: 14,
                          color: active
                              ? (color ?? scheme.primary)
                              : scheme.onSurfaceVariant,
                        ),
                ),
                const SizedBox(width: 6),
                // Rebuilt on tab changes: the title marks unsaved edits.
                ListenableBuilder(
                  listenable: tab,
                  builder: (_, _) => Text(
                    tab.title,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      color: active
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Close tab',
                  iconSize: 13,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  icon: const Icon(Icons.close),
                  onPressed: onClose,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// IDE-style "go to tab": type to filter open tabs by title or connection,
/// arrows to move, Enter to switch.
class _TabSearchDialog extends StatefulWidget {
  const _TabSearchDialog({
    required this.tabs,
    required this.activeId,
    required this.connections,
  });

  final List<WorkspaceTab> tabs;
  final String? activeId;
  final List<ConnectionConfig> connections;

  @override
  State<_TabSearchDialog> createState() => _TabSearchDialogState();
}

class _TabSearchDialogState extends State<_TabSearchDialog> {
  String _query = '';
  int _highlighted = 0;

  String? _connectionName(String id) =>
      widget.connections.where((c) => c.id == id).firstOrNull?.name;

  List<WorkspaceTab> get _matches {
    final words = _query.toLowerCase().split(RegExp(r'\s+'))
      ..removeWhere((w) => w.isEmpty);
    if (words.isEmpty) return widget.tabs;
    return [
      for (final tab in widget.tabs)
        if (_matchesAll(
          '${tab.title} ${_connectionName(tab.connectionId) ?? ''}'
              .toLowerCase(),
          words,
        ))
          tab,
    ];
  }

  static bool _matchesAll(String text, List<String> words) =>
      words.every(text.contains);

  void _move(int by, int count) {
    if (count == 0) return;
    setState(() => _highlighted = (_highlighted + by) % count);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final matches = _matches;
    final highlighted = matches.isEmpty
        ? -1
        : _highlighted.clamp(0, matches.length - 1);

    return Dialog(
      alignment: const Alignment(0, -0.6),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 440),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                _move(1, matches.length),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                _move(-1, matches.length),
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: TextField(
                  autofocus: true,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    hintText: 'Search ${widget.tabs.length} open tabs',
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (v) => setState(() {
                    _query = v;
                    _highlighted = 0;
                  }),
                  onSubmitted: (_) {
                    if (highlighted >= 0) {
                      Navigator.of(context).pop(matches[highlighted].id);
                    }
                  },
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: matches.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          'No matching tabs',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        itemCount: matches.length,
                        itemBuilder: (context, i) {
                          final tab = matches[i];
                          final color = connectionColor(
                            widget.connections,
                            tab.connectionId,
                          );
                          return ListTile(
                            dense: true,
                            selected: i == highlighted,
                            selectedTileColor: scheme.secondaryContainer,
                            leading: Icon(
                              tabIcon(tab),
                              size: 18,
                              color: color ?? scheme.onSurfaceVariant,
                            ),
                            title: Text(
                              tab.title,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: tab.id == widget.activeId
                                    ? FontWeight.w600
                                    : null,
                              ),
                            ),
                            subtitle: switch (_connectionName(
                              tab.connectionId,
                            )) {
                              final name? => Text(
                                name,
                                overflow: TextOverflow.ellipsis,
                              ),
                              null => null,
                            },
                            onTap: () => Navigator.of(context).pop(tab.id),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
