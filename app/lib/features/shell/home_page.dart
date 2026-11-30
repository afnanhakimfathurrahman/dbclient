import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../state/key_bindings.dart';
import '../../state/providers.dart';
import '../../state/workspace_tabs.dart';
import '../ai/ai_settings_dialog.dart';
import '../connections/connection_dialog.dart';
import '../editor/script_files.dart';
import '../editor/workspace.dart';
import '../navigator/navigator_pane.dart';
import 'app_menu.dart';
import 'command_palette.dart';

/// App shell: unified top bar, resizable navigator pane, and workspace.
/// Adapts gracefully to desktop, tablet, and mobile form factors.
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  static const _wideBreakpoint = 800.0;
  double _navigatorWidth = 280;
  bool _isDraggingSplitter = false;
  bool _navigatorHidden = false;

  Future<void> _handleNewQuery() => openNewSqlEditor(context, ref);

  void _toggleNavigator() =>
      setState(() => _navigatorHidden = !_navigatorHidden);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    // New query anywhere in the window, including inside the SQL editor.
    // Open file here only applies outside editors, which open into a tab
    // like their own.
    return CallbackShortcuts(
      bindings: ref.watch(keyBindingsProvider).callbacks({
        AppShortcut.newQuery: _handleNewQuery,
        AppShortcut.openFile: () => openSqlFile(context, ref),
        AppShortcut.toggleNavigator: _toggleNavigator,
        AppShortcut.commandPalette: () => showCommandPalette(context, ref),
      }),
      child: Focus(autofocus: true, child: _buildLayout(theme, scheme)),
    );
  }

  Widget _buildLayout(ThemeData theme, ColorScheme scheme) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < _wideBreakpoint) {
          return Scaffold(
            appBar: AppBar(
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Icon(
                      Icons.dns_rounded,
                      size: 18,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text('DB Client'),
                ],
              ),
              actions: [
                IconButton(
                  tooltip: 'New SQL editor',
                  icon: const Icon(Icons.add_circle_outline_rounded),
                  onPressed: _handleNewQuery,
                ),
                IconButton(
                  tooltip: 'Search everything',
                  icon: const Icon(Icons.search_rounded),
                  onPressed: () => showCommandPalette(context, ref),
                ),
                const _ThemePicker(),
                const AppOverflowMenu(),
                const SizedBox(width: 4),
              ],
            ),
            drawer: Drawer(
              width: constraints.maxWidth * 0.85,
              child: SafeArea(
                child: NavigatorPane(
                  onEditorOpened: () => Navigator.of(context).maybePop(),
                ),
              ),
            ),
            body: const SafeArea(child: Workspace()),
          );
        }

        final maxNavigator = (constraints.maxWidth * 0.45).clamp(240.0, 500.0);
        final width = _navigatorWidth.clamp(220.0, maxNavigator);

        return Scaffold(
          body: SafeArea(
            child: Column(
              children: [
                _DesktopTopBar(
                  onNewQuery: _handleNewQuery,
                  navigatorHidden: _navigatorHidden,
                  onToggleNavigator: _toggleNavigator,
                ),
                const Divider(height: 1),
                Expanded(
                  child: Row(
                    children: [
                      // Offstage keeps the tree's expanded state while hidden.
                      Offstage(
                        offstage: _navigatorHidden,
                        child: SizedBox(
                          width: width,
                          child: const NavigatorPane(),
                        ),
                      ),
                      if (!_navigatorHidden)
                        _Splitter(
                          isDragging: _isDraggingSplitter,
                          onDragStart: () =>
                              setState(() => _isDraggingSplitter = true),
                          onDragEnd: () =>
                              setState(() => _isDraggingSplitter = false),
                          onDragUpdate: (delta) {
                            setState(() {
                              _navigatorWidth = (width + delta).clamp(
                                220.0,
                                maxNavigator,
                              );
                            });
                          },
                        ),
                      const Expanded(child: Workspace()),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _DesktopTopBar extends ConsumerWidget {
  const _DesktopTopBar({
    required this.onNewQuery,
    required this.navigatorHidden,
    required this.onToggleNavigator,
  });

  final VoidCallback onNewQuery;
  final bool navigatorHidden;
  final VoidCallback onToggleNavigator;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final connections = ref.watch(connectionsProvider).value ?? const [];
    final activeTab = ref.watch(workspaceTabsProvider).active;
    final activeConfig = connections
        .where((c) => c.id == activeTab?.connectionId)
        .firstOrNull;

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(color: scheme.surfaceContainerLow),
      child: Row(
        children: [
          IconButton(
            tooltip:
                '${navigatorHidden ? 'Show' : 'Hide'} connections '
                '(${ref.watch(keyBindingsProvider).label(AppShortcut.toggleNavigator)})',
            icon: Icon(
              navigatorHidden ? Icons.menu_rounded : Icons.menu_open_rounded,
              size: 18,
            ),
            onPressed: onToggleNavigator,
          ),
          const SizedBox(width: 4),
          // Brand Logo & Title
          Container(
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [scheme.primary, scheme.primary.withValues(alpha: 0.8)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(6),
              boxShadow: [
                BoxShadow(
                  color: scheme.primary.withValues(alpha: 0.3),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            child: const Icon(Icons.dns_rounded, size: 16, color: Colors.white),
          ),
          const SizedBox(width: 8),
          Text(
            'DB Client',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 14,
              letterSpacing: -0.3,
              color: scheme.onSurface,
            ),
          ),
          if (ref.watch(appVersionProvider).value case final v?
              when v.isNotEmpty) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Text(
                'v$v',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          const SizedBox(width: 8),
          const AppMenuBar(),

          const SizedBox(width: 8),
          SizedBox(
            height: 18,
            child: VerticalDivider(color: scheme.outlineVariant),
          ),
          const SizedBox(width: 16),

          // Active Connection Badge
          if (activeConfig != null) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Color(activeConfig.color).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: Color(activeConfig.color).withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: Color(activeConfig.color),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    activeConfig.name,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(activeConfig.color),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '(${activeConfig.database})',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ] else ...[
            Text(
              'No connection selected',
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
          ],

          const Spacer(),

          // Quick Action CTAs
          FilledButton.tonalIcon(
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
            icon: const Icon(Icons.add, size: 15),
            label: const Text('New Query', style: TextStyle(fontSize: 12)),
            onPressed: onNewQuery,
          ),
          const SizedBox(width: 6),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
            icon: const Icon(Icons.cable_rounded, size: 15),
            label: const Text('Connection', style: TextStyle(fontSize: 12)),
            onPressed: () => showConnectionDialog(context),
          ),
          const SizedBox(width: 10),
          IconButton(
            tooltip: 'AI assistant',
            icon: const Icon(Icons.auto_awesome_outlined, size: 18),
            onPressed: () => showAiSettingsDialog(context),
          ),
          IconButton(
            tooltip:
                'Search everything (${ref.watch(keyBindingsProvider).label(AppShortcut.commandPalette)})',
            icon: const Icon(Icons.search_rounded, size: 18),
            onPressed: () => showCommandPalette(context, ref),
          ),
          const _ThemePicker(iconSize: 18),
        ],
      ),
    );
  }
}

/// An ergonomic vertical splitter with generous hit zone and visual hover/drag feedback.
class _Splitter extends StatefulWidget {
  const _Splitter({
    required this.isDragging,
    required this.onDragStart,
    required this.onDragEnd,
    required this.onDragUpdate,
  });

  final bool isDragging;
  final VoidCallback onDragStart;
  final VoidCallback onDragEnd;
  final ValueChanged<double> onDragUpdate;

  @override
  State<_Splitter> createState() => _SplitterState();
}

class _SplitterState extends State<_Splitter> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final highlighted = _isHovered || widget.isDragging;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: (_) => widget.onDragStart(),
        onHorizontalDragEnd: (_) => widget.onDragEnd(),
        onHorizontalDragCancel: () => widget.onDragEnd(),
        onHorizontalDragUpdate: (d) => widget.onDragUpdate(d.delta.dx),
        child: SizedBox(
          width: 9,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: highlighted ? 2 : 1,
                color: highlighted ? scheme.primary : scheme.outlineVariant,
              ),
              if (highlighted)
                Container(
                  width: 5,
                  height: 32,
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Theme menu: each preset with a swatch of its background and accent.
class _ThemePicker extends ConsumerWidget {
  const _ThemePicker({this.iconSize});

  final double? iconSize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(appThemeProvider);
    return PopupMenuButton<AppThemePreset>(
      tooltip: 'Theme',
      icon: Icon(Icons.palette_outlined, size: iconSize),
      initialValue: current,
      onSelected: ref.read(appThemeProvider.notifier).select,
      itemBuilder: (context) => [
        for (final preset in AppThemePreset.values)
          PopupMenuItem(
            value: preset,
            height: 38,
            child: Row(
              children: [
                _Swatch(buildThemeForPreset(preset).colorScheme),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    preset.label,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (preset == current) ...[
                  const SizedBox(width: 10),
                  Icon(
                    Icons.check_rounded,
                    size: 16,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

class _Swatch extends StatelessWidget {
  const _Swatch(this.scheme);

  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 22,
      height: 16,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Theme.of(context).colorScheme.outline),
      ),
      alignment: Alignment.bottomRight,
      padding: const EdgeInsets.all(3),
      child: Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(
          color: scheme.primary,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}
