import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../drivers/driver.dart';
import '../../state/providers.dart';
import '../../state/workspace_tabs.dart';
import '../connections/connection_dialog.dart';

enum _Page { sessions, locks }

/// Session manager: who is connected, what they run, which sessions wait on
/// locks and which hold them, with cancel and kill to release them.
class SessionsView extends ConsumerStatefulWidget {
  const SessionsView({super.key, required this.tab});

  final SessionsTab tab;

  @override
  ConsumerState<SessionsView> createState() => _SessionsViewState();
}

class _SessionsViewState extends ConsumerState<SessionsView> {
  static const _refreshEvery = Duration(seconds: 5);

  final _filter = TextEditingController();
  _Page _page = _Page.sessions;
  bool _hideIdle = false;
  bool _onlyLockIssues = false;
  String? _selected;
  Timer? _timer;

  SessionsTab get tab => widget.tab;

  @override
  void initState() {
    super.initState();
    if (tab.loadedAt == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refresh();
      });
    }
    _syncTimer();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _filter.dispose();
    super.dispose();
  }

  void _syncTimer() {
    _timer?.cancel();
    _timer = tab.autoRefresh
        ? Timer.periodic(_refreshEvery, (_) {
            if (!tab.busy) _refresh(prompt: false);
          })
        : null;
  }

  /// The connected driver; with [prompt] false, null unless already
  /// connected (auto-refresh shouldn't pop up a password prompt).
  Future<SqlDriver?> _driver({bool prompt = true}) async {
    final connected = ref.read(sqlDriverProvider(tab.connectionId));
    if (connected != null || !prompt) return connected;
    final config = (ref.read(connectionsProvider).value ?? const [])
        .where((c) => c.id == tab.connectionId)
        .firstOrNull;
    if (config == null) return null;
    return connectSqlWithPrompt(context, ref, config);
  }

  Future<void> _refresh({bool prompt = true}) async {
    final driver = await _driver(prompt: prompt);
    if (driver != null) await tab.refresh(driver);
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _kill(SessionInfo session, {required bool queryOnly}) async {
    final driver = await _driver();
    if (driver == null || !mounted) return;
    final onlyQueries = !driver.features.contains(SqlFeature.locks);
    if (!queryOnly) {
      final confirmed = await _confirmKill(session, onlyQueries: onlyQueries);
      if (confirmed != true) return;
    }
    try {
      await tab.kill(driver, session.id, queryOnly: queryOnly);
      _snack(
        queryOnly
            ? 'Cancel sent to ${session.id}'
            : 'Session ${session.id} killed',
      );
    } on DriverException catch (e) {
      _snack('$e');
    }
  }

  Future<bool?> _confirmKill(SessionInfo session, {required bool onlyQueries}) {
    final waiting = tab.sessions
        .where((s) => s.blockedBy.contains(session.id))
        .length;
    return showDialog<bool>(
      context: context,
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        return AlertDialog(
          title: Text(
            onlyQueries
                ? 'Kill query ${session.id}?'
                : 'Kill session ${session.id}?',
          ),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  [
                    if (session.user.isNotEmpty) session.user,
                    if (session.database.isNotEmpty) session.database,
                    if (session.client.isNotEmpty) session.client,
                  ].join(' · '),
                ),
                const SizedBox(height: 8),
                Text(
                  onlyQueries
                      ? 'The query stops and its work is lost.'
                      : 'The connection is closed: its open transaction is '
                            'rolled back and its locks are released.',
                ),
                if (waiting > 0) ...[
                  const SizedBox(height: 8),
                  Text(
                    '$waiting waiting session${waiting == 1 ? '' : 's'} '
                    'will be able to continue.',
                    style: TextStyle(color: scheme.primary),
                  ),
                ],
                if (session.query.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 140),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: scheme.outlineVariant),
                    ),
                    child: SingleChildScrollView(
                      child: Text(
                        session.query,
                        style: monoStyle.copyWith(fontSize: 11.5),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Kill'),
            ),
          ],
        );
      },
    );
  }

  List<SessionInfo> _visibleSessions() {
    final query = _filter.text.trim().toLowerCase();
    final blocking = tab.blocking;
    return [
      for (final s in tab.sessions)
        if ((!_hideIdle || s.state != 'idle') &&
            (!_onlyLockIssues || s.blocked || blocking.contains(s.id)) &&
            (query.isEmpty ||
                [
                  s.id,
                  s.user,
                  s.database,
                  s.client,
                  s.application,
                  s.state,
                  s.query,
                ].any((v) => v.toLowerCase().contains(query))))
          s,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final driver = ref.watch(sqlDriverProvider(tab.connectionId));
    final hasLocks = driver?.features.contains(SqlFeature.locks) ?? true;
    return ListenableBuilder(
      listenable: tab,
      builder: (context, _) {
        final selected = tab.sessions
            .where((s) => s.id == _selected)
            .firstOrNull;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _toolbar(hasLocks),
            const Divider(height: 1),
            if (tab.busy) const LinearProgressIndicator(minHeight: 2),
            Expanded(child: _body(hasLocks)),
            if (selected != null) ...[
              const Divider(height: 1),
              _Details(
                session: selected,
                blocking: [
                  for (final s in tab.sessions)
                    if (s.blockedBy.contains(selected.id)) s.id,
                ],
                locks: [
                  for (final l in tab.locks)
                    if (l.sessionId == selected.id) l,
                ],
                hasLocks: hasLocks,
                onSelect: (id) => setState(() => _selected = id),
                onKill: (session, {required queryOnly}) =>
                    _kill(session, queryOnly: queryOnly),
                sessionById: (id) =>
                    tab.sessions.where((s) => s.id == id).firstOrNull,
                onClose: () => setState(() => _selected = null),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _toolbar(bool hasLocks) {
    final scheme = Theme.of(context).colorScheme;
    final waiting = tab.sessions.where((s) => s.blocked).length;
    final blocking = tab.blocking.length;
    final loadedAt = tab.loadedAt;
    Widget badge(String text, Color color) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
    return Container(
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (hasLocks)
            SegmentedButton<_Page>(
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              segments: const [
                ButtonSegment(
                  value: _Page.sessions,
                  icon: Icon(Icons.people_alt_outlined, size: 15),
                  label: Text('Sessions'),
                ),
                ButtonSegment(
                  value: _Page.locks,
                  icon: Icon(Icons.lock_outline_rounded, size: 15),
                  label: Text('Locks'),
                ),
              ],
              selected: {_page},
              onSelectionChanged: (s) => setState(() => _page = s.first),
            ),
          badge(
            '${tab.sessions.length} '
            '${hasLocks ? 'sessions' : 'running queries'}',
            scheme.onSurfaceVariant,
          ),
          if (waiting > 0)
            badge('$waiting waiting on locks', Colors.amber.shade800),
          if (blocking > 0) badge('$blocking blocking', scheme.error),
          SizedBox(
            width: 220,
            height: 34,
            child: TextField(
              controller: _filter,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(fontSize: 12.5),
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search_rounded, size: 16),
                hintText: 'Filter user, database, query…',
              ),
            ),
          ),
          if (_page == _Page.sessions) ...[
            FilterChip(
              label: const Text('Hide idle'),
              selected: _hideIdle,
              onSelected: (v) => setState(() => _hideIdle = v),
            ),
            if (hasLocks)
              FilterChip(
                label: const Text('Only lock waits'),
                selected: _onlyLockIssues,
                onSelected: (v) => setState(() => _onlyLockIssues = v),
              ),
          ] else
            FilterChip(
              label: const Text('Only contended'),
              selected: _onlyLockIssues,
              onSelected: (v) => setState(() => _onlyLockIssues = v),
            ),
          FilterChip(
            avatar: const Icon(Icons.autorenew_rounded, size: 15),
            label: Text('Auto ${_refreshEvery.inSeconds}s'),
            selected: tab.autoRefresh,
            onSelected: (v) {
              setState(() => tab.autoRefresh = v);
              _syncTimer();
            },
          ),
          FilledButton.tonalIcon(
            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('Refresh'),
            onPressed: tab.busy ? null : _refresh,
          ),
          if (loadedAt != null)
            Text(
              'Updated ${TimeOfDay.fromDateTime(loadedAt).format(context)}',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
        ],
      ),
    );
  }

  Widget _body(bool hasLocks) {
    final scheme = Theme.of(context).colorScheme;
    if (tab.error case final error?) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: SelectableText(
            '$error',
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.error),
          ),
        ),
      );
    }
    if (tab.loadedAt == null) return const SizedBox.shrink();
    return _page == _Page.locks && hasLocks
        ? _locksTable()
        : _sessionsTable(hasLocks);
  }

  Widget _sessionsTable(bool hasLocks) {
    final sessions = _visibleSessions();
    final blocking = tab.blocking;
    final scheme = Theme.of(context).colorScheme;
    if (sessions.isEmpty) {
      return Center(
        child: Text(
          'No sessions match',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return _Table(
      columns: const [
        ('', 28),
        ('ID', 90),
        ('User', 110),
        ('Database', 110),
        ('Client', 130),
        ('Application', 130),
        ('State', 130),
        ('Duration', 80),
        ('Waiting on', 170),
        ('Blocked by', 100),
        ('Query', 0),
        ('', 40),
      ],
      rowCount: sessions.length,
      selected: (i) => sessions[i].id == _selected,
      onTap: (i) => setState(
        () => _selected = _selected == sessions[i].id ? null : sessions[i].id,
      ),
      rowColor: (i) {
        final s = sessions[i];
        if (blocking.contains(s.id)) return scheme.error.withValues(alpha: 0.1);
        if (s.blocked) return Colors.amber.withValues(alpha: 0.12);
        return null;
      },
      cells: (i) {
        final s = sessions[i];
        final isBlocking = blocking.contains(s.id);
        return [
          Tooltip(
            message: isBlocking
                ? 'Holds locks others wait for'
                : s.blocked
                ? 'Waiting on a lock'
                : s.own
                ? "This app's connection"
                : s.state,
            child: Icon(
              isBlocking
                  ? Icons.lock_rounded
                  : s.blocked
                  ? Icons.hourglass_top_rounded
                  : s.own
                  ? Icons.person_pin_circle_outlined
                  : s.state == 'idle'
                  ? Icons.circle_outlined
                  : Icons.circle,
              size: isBlocking || s.blocked || s.own ? 15 : 9,
              color: isBlocking
                  ? scheme.error
                  : s.blocked
                  ? Colors.amber.shade800
                  : s.state == 'idle'
                  ? scheme.outline
                  : Colors.green.shade600,
            ),
          ),
          _text(s.own ? '${s.id} (this app)' : s.id, mono: true),
          _text(s.user),
          _text(s.database),
          _text(s.client),
          _text(s.application),
          _text(s.state),
          _text(_formatDuration(s.duration)),
          _text(s.waitingOn),
          _text(s.blockedBy.join(', '), mono: true),
          _text(s.query.replaceAll(RegExp(r'\s+'), ' '), mono: true),
          _SessionMenu(
            session: s,
            onlyQueries: !hasLocks,
            onKill: (queryOnly) => _kill(s, queryOnly: queryOnly),
          ),
        ];
      },
    );
  }

  Widget _locksTable() {
    final scheme = Theme.of(context).colorScheme;
    final contended = {
      for (final l in tab.locks)
        if (!l.granted) l.target,
    };
    final query = _filter.text.trim().toLowerCase();
    final locks = [
      for (final l in tab.locks)
        if ((!_onlyLockIssues || contended.contains(l.target)) &&
            (query.isEmpty ||
                [
                  l.sessionId,
                  l.type,
                  l.mode,
                  l.target,
                ].any((v) => v.toLowerCase().contains(query))))
          l,
    ];
    if (locks.isEmpty) {
      return Center(
        child: Text(
          _onlyLockIssues ? 'No session waits on a lock' : 'No locks',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return _Table(
      columns: const [
        ('Session', 110),
        ('Status', 100),
        ('Type', 130),
        ('Mode', 190),
        ('Locked object', 0),
      ],
      rowCount: locks.length,
      selected: (i) => locks[i].sessionId == _selected,
      onTap: (i) => setState(() => _selected = locks[i].sessionId),
      rowColor: (i) => locks[i].granted
          ? (contended.contains(locks[i].target)
                ? scheme.error.withValues(alpha: 0.08)
                : null)
          : Colors.amber.withValues(alpha: 0.12),
      cells: (i) {
        final l = locks[i];
        return [
          _text(l.sessionId, mono: true),
          Row(
            children: [
              Icon(
                l.granted ? Icons.lock_rounded : Icons.hourglass_top_rounded,
                size: 13,
                color: l.granted
                    ? scheme.onSurfaceVariant
                    : Colors.amber.shade800,
              ),
              const SizedBox(width: 4),
              Flexible(child: _text(l.granted ? 'held' : 'waiting')),
            ],
          ),
          _text(l.type),
          _text(l.mode),
          _text(l.target, mono: true),
        ];
      },
    );
  }

  Widget _text(String text, {bool mono = false}) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: mono
        ? monoStyle.copyWith(fontSize: 12)
        : const TextStyle(fontSize: 12.5),
  );
}

/// `12s`, `4m 05s`, `2h 03m`, `3d 4h`.
String _formatDuration(Duration? d) {
  if (d == null) return '';
  final s = d.inSeconds;
  String two(int n) => n.toString().padLeft(2, '0');
  if (s < 60) return '${s}s';
  if (s < 3600) return '${s ~/ 60}m ${two(s % 60)}s';
  if (s < 86400) return '${s ~/ 3600}h ${two(s % 3600 ~/ 60)}m';
  return '${s ~/ 86400}d ${s % 86400 ~/ 3600}h';
}

/// A header and rows of fixed-width columns; a width of 0 takes the rest
/// (at least 300). Scrolls sideways when the window is narrow.
class _Table extends StatelessWidget {
  const _Table({
    required this.columns,
    required this.rowCount,
    required this.cells,
    required this.selected,
    required this.onTap,
    required this.rowColor,
  });

  final List<(String, double)> columns;
  final int rowCount;
  final List<Widget> Function(int row) cells;
  final bool Function(int row) selected;
  final void Function(int row) onTap;
  final Color? Function(int row) rowColor;

  static const _padding = 8.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fixed = columns.fold(0.0, (sum, c) => sum + c.$2 + _padding * 2);
    return LayoutBuilder(
      builder: (context, constraints) {
        final rest = math.max(300.0, constraints.maxWidth - fixed);
        final width = fixed + rest;
        double widthOf(double w) => w == 0 ? rest : w;
        Widget row(List<Widget> children) => Row(
          children: [
            for (final (i, child) in children.indexed)
              Container(
                width: widthOf(columns[i].$2) + _padding * 2,
                padding: const EdgeInsets.symmetric(horizontal: _padding),
                alignment: Alignment.centerLeft,
                child: child,
              ),
          ],
        );
        return Scrollbar(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: width,
              child: Column(
                children: [
                  Container(
                    height: 32,
                    color: scheme.surfaceContainer,
                    child: row([
                      for (final (name, _) in columns)
                        Text(
                          name,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ]),
                  ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: rowCount,
                      itemExtent: 34,
                      itemBuilder: (context, i) => Material(
                        color: selected(i)
                            ? scheme.primary.withValues(alpha: 0.14)
                            : rowColor(i) ?? Colors.transparent,
                        child: InkWell(
                          onTap: () => onTap(i),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: theme.dividerColor.withValues(
                                    alpha: 0.5,
                                  ),
                                ),
                              ),
                            ),
                            child: row(cells(i)),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SessionMenu extends StatelessWidget {
  const _SessionMenu({
    required this.session,
    required this.onlyQueries,
    required this.onKill,
  });

  final SessionInfo session;
  final bool onlyQueries;
  final void Function(bool queryOnly) onKill;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
    tooltip: 'Actions',
    padding: EdgeInsets.zero,
    icon: const Icon(Icons.more_horiz_rounded, size: 18),
    onSelected: (action) => switch (action) {
      'cancel' => onKill(true),
      'kill' => onKill(false),
      'copy' => Clipboard.setData(ClipboardData(text: session.query)),
      _ => null,
    },
    itemBuilder: (_) => [
      if (!onlyQueries)
        PopupMenuItem(
          value: 'cancel',
          enabled: !session.own && session.state != 'idle',
          child: const Text('Cancel query'),
        ),
      PopupMenuItem(
        value: 'kill',
        enabled: !session.own,
        child: Text(onlyQueries ? 'Kill query…' : 'Kill session…'),
      ),
      PopupMenuItem(
        value: 'copy',
        enabled: session.query.isNotEmpty,
        child: const Text('Copy query'),
      ),
    ],
  );
}

/// The selected session: its full query, who it waits for and who waits
/// for it, with kill buttons to release the locks.
class _Details extends StatelessWidget {
  const _Details({
    required this.session,
    required this.blocking,
    required this.locks,
    required this.hasLocks,
    required this.onSelect,
    required this.onKill,
    required this.sessionById,
    required this.onClose,
  });

  final SessionInfo session;

  /// Sessions waiting for this one.
  final List<String> blocking;
  final List<LockInfo> locks;
  final bool hasLocks;
  final void Function(String id) onSelect;
  final void Function(SessionInfo session, {required bool queryOnly}) onKill;
  final SessionInfo? Function(String id) sessionById;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget idChip(String id, {required bool kill}) {
      final other = sessionById(id);
      return InputChip(
        visualDensity: VisualDensity.compact,
        label: Text(
          other == null ? id : '$id · ${other.user} · ${other.state}',
          style: monoStyle.copyWith(fontSize: 11.5),
        ),
        onPressed: () => onSelect(id),
        deleteIcon: kill && other != null && !other.own
            ? Tooltip(
                message: 'Kill $id to release its locks',
                child: Icon(Icons.close_rounded, size: 15, color: scheme.error),
              )
            : null,
        onDeleted: kill && other != null && !other.own
            ? () => onKill(other, queryOnly: false)
            : null,
      );
    }

    final held = locks.where((l) => l.granted).length;
    final waiting = locks.length - held;
    return Container(
      height: 220,
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                hasLocks ? 'Session ${session.id}' : 'Query ${session.id}',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  [
                    if (session.user.isNotEmpty) session.user,
                    if (session.database.isNotEmpty) session.database,
                    if (session.state.isNotEmpty) session.state,
                    if (session.duration != null)
                      _formatDuration(session.duration),
                    if (hasLocks) '$held locks held, $waiting waiting',
                  ].join(' · '),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const Spacer(),
              if (hasLocks)
                TextButton(
                  onPressed: session.own || session.state == 'idle'
                      ? null
                      : () => onKill(session, queryOnly: true),
                  child: const Text('Cancel query'),
                ),
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: scheme.error,
                ),
                icon: const Icon(Icons.power_settings_new_rounded, size: 16),
                label: Text(hasLocks ? 'Kill session' : 'Kill query'),
                onPressed: session.own
                    ? null
                    : () => onKill(session, queryOnly: false),
              ),
              IconButton(
                tooltip: 'Close',
                icon: const Icon(Icons.close_rounded, size: 18),
                onPressed: onClose,
              ),
            ],
          ),
          if (session.blocked || blocking.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (session.blocked) ...[
                    Text(
                      'Waiting for:',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.amber.shade800,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    for (final id in session.blockedBy) idChip(id, kill: true),
                  ],
                  if (blocking.isNotEmpty) ...[
                    Text(
                      'Blocking:',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.error,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    for (final id in blocking) idChip(id, kill: false),
                  ],
                ],
              ),
            ),
          Expanded(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  session.query.isEmpty ? '(no query)' : session.query,
                  style: monoStyle.copyWith(fontSize: 12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
