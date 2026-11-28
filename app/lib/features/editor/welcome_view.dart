/// The home page shown when no tab is open: quick actions, recent
/// connections and scripts, and a line of key hints.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/theme.dart';
import '../../drivers/driver.dart';
import '../../state/key_bindings.dart';
import '../../state/providers.dart';
import '../../state/recents.dart';
import '../../state/workspace_tabs.dart';
import '../connections/connection_dialog.dart';
import '../connections/connection_transfer_dialog.dart';
import '../shell/shortcuts_dialog.dart';
import 'script_files.dart';

/// How many recent connections and scripts are listed.
const _recentCount = 5;

class WelcomeView extends ConsumerWidget {
  const WelcomeView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final connections = ref.watch(connectionsProvider).value ?? const [];
    final firstRun = connections.isEmpty;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      scheme.primary.withValues(alpha: 0.15),
                      scheme.secondary.withValues(alpha: 0.1),
                    ],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: scheme.primary.withValues(alpha: 0.25),
                  ),
                ),
                child: Icon(
                  Icons.terminal_rounded,
                  size: 30,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(height: 14),
              Text(
                'Welcome to DB Client',
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.5,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                firstRun
                    ? 'Add your first connection to get started, or bring '
                          'them over from another tool.'
                    : 'Direct cross-platform database IDE. Connect directly '
                          'to real databases without intermediaries.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 24),
              if (firstRun)
                const _FirstRunActions()
              else ...[
                const _QuickActions(),
                const SizedBox(height: 24),
                _Recents(connections: connections),
                const SizedBox(height: 20),
                const _KeyHints(),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Lays [children] out in a row, or a column when narrow.
class _Responsive extends StatelessWidget {
  const _Responsive({
    required this.minWidth,
    required this.gap,
    required this.children,
  });

  /// Below this width, [children] are stacked.
  final double minWidth;
  final double gap;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < minWidth) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, c) in children.indexed) ...[
                if (i > 0) SizedBox(height: gap),
                c,
              ],
            ],
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, c) in children.indexed) ...[
                if (i > 0) SizedBox(width: gap),
                Expanded(child: c),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _FirstRunActions extends ConsumerWidget {
  const _FirstRunActions();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return _Responsive(
      minWidth: 460,
      gap: 12,
      children: [
        _ActionCard(
          icon: Icons.add_circle_outline_rounded,
          iconColor: scheme.primary,
          title: 'Add Connection',
          subtitle:
              'PostgreSQL, MySQL, SQL Server, Oracle, ClickHouse, '
              'MongoDB or Redis',
          highlighted: true,
          onTap: () => showConnectionDialog(context),
        ),
        _ActionCard(
          icon: Icons.download_rounded,
          iconColor: const Color(0xFF8B5CF6),
          title: 'Import Connections',
          subtitle: 'From DB Client, DBeaver, MongoDB Compass or a URI list',
          onTap: () => importConnections(context, ref),
        ),
      ],
    );
  }
}

class _QuickActions extends ConsumerWidget {
  const _QuickActions();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final keys = ref.watch(keyBindingsProvider);
    return _Responsive(
      minWidth: 520,
      gap: 12,
      children: [
        _ActionCard(
          icon: Icons.code_rounded,
          iconColor: const Color(0xFF10B981),
          title: 'New SQL Query',
          subtitle: 'Write and run SQL with live results',
          badge: keys.label(AppShortcut.newQuery),
          onTap: () => openNewSqlEditor(context, ref),
        ),
        _ActionCard(
          icon: Icons.file_open_outlined,
          iconColor: const Color(0xFFF59E0B),
          title: 'Open SQL File',
          subtitle: 'Open a .sql script in a new editor',
          badge: keys.label(AppShortcut.openFile),
          onTap: () => openSqlFile(context, ref),
        ),
        _ActionCard(
          icon: Icons.add_circle_outline_rounded,
          iconColor: scheme.primary,
          title: 'Add Connection',
          subtitle: 'Connect directly to a database server',
          onTap: () => showConnectionDialog(context),
        ),
      ],
    );
  }
}

class _ActionCard extends StatelessWidget {
  const _ActionCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.badge,
    this.highlighted = false,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final String? badge;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: highlighted
          ? scheme.primary.withValues(alpha: 0.08)
          : scheme.surfaceContainer,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: highlighted
                  ? scheme.primary.withValues(alpha: 0.5)
                  : scheme.outlineVariant,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: iconColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(icon, size: 18, color: iconColor),
                  ),
                  const Spacer(),
                  if (badge != null) KeyCap(badge!),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Connects to [config] and opens what suits its engine: a SQL editor, a
/// MongoDB shell or the Redis key browser.
Future<void> openConnectionTab(
  BuildContext context,
  WidgetRef ref,
  ConnectionConfig config,
) async {
  final driver = await connectWithPrompt(context, ref, config);
  if (driver == null) return;
  final tabs = ref.read(workspaceTabsProvider.notifier);
  switch (config.engine.family) {
    case EngineFamily.relational:
      tabs.open(config.id);
    case EngineFamily.document:
      tabs.openMongoEditor(
        config.id,
        config.database.isEmpty ? 'test' : config.database,
      );
    case EngineFamily.keyValue:
      tabs.openRedis(config.id, int.tryParse(config.database) ?? 0);
  }
}

class _Recents extends ConsumerWidget {
  const _Recents({required this.connections});

  final List<ConnectionConfig> connections;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final recents = ref.watch(recentsProvider);
    final byId = {for (final c in connections) c.id: c};
    // Recently used first, then the other saved ones.
    final recentConnections = [
      for (final id in recents.connectionIds) ?byId[id],
      for (final c in connections)
        if (!recents.connectionIds.contains(c.id)) c,
    ].take(_recentCount).toList();
    final scripts = recents.scripts.take(_recentCount).toList();
    final muted = TextStyle(fontSize: 12, color: scheme.onSurfaceVariant);

    return _Responsive(
      minWidth: 520,
      gap: 24,
      children: [
        _Section(
          title: recents.connectionIds.isEmpty
              ? 'CONNECTIONS'
              : 'RECENT CONNECTIONS',
          children: [
            for (final c in recentConnections)
              _RecentTile(
                leading: Icon(Icons.circle, size: 9, color: Color(c.color)),
                title: c.name,
                detail: [
                  c.engine.label,
                  ?connectionColorLabels[c.color],
                ].join(' · '),
                onTap: () => openConnectionTab(context, ref, c),
              ),
          ],
        ),
        _Section(
          title: 'RECENT FILES & QUERIES',
          children: [
            if (scripts.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  'Files and saved queries you open appear here.',
                  style: muted,
                ),
              ),
            for (final s in scripts)
              _RecentTile(
                leading: Icon(
                  s.isFile
                      ? Icons.description_outlined
                      : Icons.bookmark_outline_rounded,
                  size: 15,
                  color: scheme.onSurfaceVariant,
                ),
                title: s.name,
                detail: s.isFile
                    ? _shortDir(s.path!)
                    : byId[s.connectionId]?.name ?? '',
                tooltip: s.path,
                onTap: () => openRecentScript(context, ref, s),
                onRemove: () =>
                    ref.read(recentsProvider.notifier).removeScript(s),
              ),
          ],
        ),
      ],
    );
  }
}

/// The folder of [path], with the home directory shortened to `~`.
String _shortDir(String path) {
  final dir = p.dirname(path);
  final home =
      Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
  if (home != null && home.isNotEmpty && p.isWithin(home, dir)) {
    return p.join('~', p.relative(dir, from: home));
  }
  return dir;
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 8, bottom: 4),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        ...children,
      ],
    );
  }
}

class _RecentTile extends StatefulWidget {
  const _RecentTile({
    required this.leading,
    required this.title,
    required this.detail,
    required this.onTap,
    this.tooltip,
    this.onRemove,
  });

  final Widget leading;
  final String title;
  final String detail;
  final String? tooltip;
  final VoidCallback onTap;

  /// Shows a remove button on hover.
  final VoidCallback? onRemove;

  @override
  State<_RecentTile> createState() => _RecentTileState();
}

class _RecentTileState extends State<_RecentTile> {
  var _hovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tile = InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: widget.onTap,
      onHover: (h) => setState(() => _hovered = h),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        child: Row(
          children: [
            SizedBox(width: 18, child: Center(child: widget.leading)),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                widget.title,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: scheme.primary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                widget.detail,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ),
            if (widget.onRemove != null)
              Opacity(
                opacity: _hovered ? 1 : 0,
                child: InkWell(
                  borderRadius: BorderRadius.circular(4),
                  onTap: widget.onRemove,
                  child: Tooltip(
                    message: 'Remove from recent',
                    child: Icon(
                      Icons.close_rounded,
                      size: 14,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    return widget.tooltip == null
        ? tile
        : Tooltip(
            message: widget.tooltip!,
            waitDuration: const Duration(milliseconds: 600),
            child: tile,
          );
  }
}

/// One line of the most used keys, and a link to all of them.
class _KeyHints extends ConsumerWidget {
  const _KeyHints();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final keys = ref.watch(keyBindingsProvider);
    final hints = [
      ('run', keys.label(AppShortcut.runStatement)),
      ('run script', keys.label(AppShortcut.runScript)),
      ('save', keys.label(AppShortcut.save)),
      ('find', fixedShortcuts.first.$2),
    ];
    final muted = TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant);
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 14,
      runSpacing: 6,
      children: [
        for (final (label, combo) in hints)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              KeyCap(combo),
              const SizedBox(width: 5),
              Text(label, style: muted),
            ],
          ),
        TextButton(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            textStyle: const TextStyle(fontSize: 11.5),
          ),
          onPressed: () => showShortcutsDialog(context),
          child: const Text('All shortcuts…'),
        ),
      ],
    );
  }
}
