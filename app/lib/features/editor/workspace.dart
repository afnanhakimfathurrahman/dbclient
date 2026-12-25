import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show HitTestResult;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/pgsql.dart';
import 'package:re_highlight/re_highlight.dart' show Mode;
import 'package:re_highlight/styles/atom-one-dark.dart';
import 'package:re_highlight/styles/atom-one-light.dart';

import '../../app/theme.dart';
import '../../drivers/driver.dart';
import '../../drivers/sql_dialect.dart';
import '../../drivers/sql_formatter.dart';
import '../../drivers/sql_splitter.dart';
import '../../state/key_bindings.dart';
import '../../state/workspace_tabs.dart';
import '../../state/providers.dart';
import '../ai/ask_ai_dialog.dart';
import '../connections/connection_dialog.dart';
import '../history/history_dialog.dart';
import '../documents/collection_view.dart';
import '../documents/collections_view.dart';
import '../documents/mongo_editor_view.dart';
import '../inspector/inspector_view.dart';
import '../keyvalue/redis_view.dart';
import '../sessions/sessions_view.dart';
import '../results/results_view.dart';
import 'format_code.dart';
import 'key_bar.dart';
import 'find_panel.dart';
import 'object_link.dart';
import 'production_guard.dart';
import 'script_files.dart';
import 'tab_strip.dart';
import 'welcome_view.dart';
import 'sql_autocomplete.dart';
import 'sql_params_dialog.dart';

/// Editor tabs plus the active tab's editor and results.
class Workspace extends ConsumerWidget {
  const Workspace({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(workspaceTabsProvider);
    final active = state.active;
    if (active == null) return const WelcomeView();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WorkspaceTabStrip(state: state),
        const Divider(),
        Expanded(
          child: switch (active) {
            EditorTab() => EditorView(key: ValueKey(active.id), tab: active),
            InspectorTab() => InspectorView(
              key: ValueKey(active.id),
              tab: active,
            ),
            CollectionTab() => CollectionView(
              key: ValueKey(active.id),
              tab: active,
            ),
            CollectionsTab() => CollectionsView(
              key: ValueKey(active.id),
              tab: active,
            ),
            MongoEditorTab() => MongoEditorView(
              key: ValueKey(active.id),
              tab: active,
            ),
            RedisTab() => RedisView(key: ValueKey(active.id), tab: active),
            SessionsTab() => SessionsView(
              key: ValueKey(active.id),
              tab: active,
            ),
          },
        ),
      ],
    );
  }
}

class _RunIntent extends Intent {
  const _RunIntent({required this.script});

  final bool script;
}

class _CancelIntent extends Intent {
  const _CancelIntent();
}

/// Esc cancels the running query; while idle the key passes through to the
/// editor (e.g. to close autocomplete).
class _CancelAction extends Action<_CancelIntent> {
  _CancelAction(this.tab);

  final EditorTab Function() tab;

  @override
  bool isEnabled(_CancelIntent intent) => tab().running;

  @override
  Object? invoke(_CancelIntent intent) => tab().cancel();
}

/// Toolbar, SQL editor and results for one tab.
class EditorView extends ConsumerStatefulWidget {
  const EditorView({super.key, required this.tab});

  final EditorTab tab;

  @override
  ConsumerState<EditorView> createState() => _EditorViewState();
}

class _EditorViewState extends ConsumerState<EditorView> {
  /// Completion from the connection's cached metadata; reads the tab's
  /// current connection each time, since it can be switched.
  late final _completion = SqlPromptsBuilder(
    controller: widget.tab.controller,
    catalog: () => ProviderSqlCatalog(ref, widget.tab.connectionId),
    dialect: () =>
        ref.read(sqlDriverProvider(widget.tab.connectionId))?.dialect ??
        postgresDialect,
  );

  double _editorFraction = 0.45;

  /// Focus is in the editor; shows the key bar on phones.
  bool _editorFocused = false;

  EditorTab get tab => widget.tab;

  Future<void> _run({required bool script}) async {
    final connections = ref.read(connectionsProvider).value ?? const [];
    final config = connections
        .where((c) => c.id == tab.connectionId)
        .firstOrNull;
    if (config == null) {
      _snack('This tab\'s connection no longer exists.');
      return;
    }
    final blocks = sqlBlocksFor(config.engine);
    var statements = script
        ? tab.allStatements(blocks: blocks)
        : [?tab.currentStatement(blocks: blocks)];
    if (statements.isEmpty) {
      _snack('Nothing to run.');
      return;
    }
    final bound = await _bindParams(statements);
    if (bound == null || !mounted) return;
    statements = bound;
    if (!await confirmSqlRun(context, config, statements) || !mounted) return;
    final driver = await connectSqlWithPrompt(context, ref, config);
    if (driver == null) return;
    final sessions = ref.read(sessionsProvider.notifier);
    await tab.run(
      statements,
      driver,
      ref.read(historyRepositoryProvider),
      // A statement that ignored the cancel still holds the connection.
      onAbandon: () => sessions.disconnect(config.id),
    );
  }

  /// [statements] with their `:name` / `?` parameters replaced by values
  /// the user enters; null if they cancel.
  Future<List<String>?> _bindParams(List<String> statements) async {
    final params = <List<SqlParam>>[];
    var positional = 1;
    for (final sql in statements) {
      final found = findSqlParams(sql, firstPositional: positional);
      positional += found.where((p) => p.positional).length;
      params.add(found);
    }
    final names = {
      for (final list in params)
        for (final p in list) p.name,
    }.toList();
    if (names.isEmpty) return statements;
    final choice = await showSqlParamsDialog(
      context,
      names: names,
      remembered: tab.paramValues,
    );
    if (choice == null) return null;
    final values = choice.values;
    if (values == null) return statements;
    return [
      for (final (i, sql) in statements.indexed)
        bindSqlParams(sql, params[i], values),
    ];
  }

  /// Generates SQL from a description with the AI assistant and puts it
  /// in the editor; the user runs it.
  Future<void> _askAi() async {
    final connections = ref.read(connectionsProvider).value ?? const [];
    final config = connections
        .where((c) => c.id == tab.connectionId)
        .firstOrNull;
    if (config == null) {
      _snack('Choose a connection first.');
      return;
    }
    // The assistant reads the schema, so it needs an open connection.
    final driver = await connectSqlWithPrompt(context, ref, config);
    if (driver == null || !mounted) return;
    final failed = tab.outcomes.where((o) => o.error != null).firstOrNull;
    final error = failed?.error;
    final result = await showAskAiDialog(
      context,
      connectionId: config.id,
      engine: config.engine,
      chat: tab.aiChat,
      defaultSchema: config.defaultSchema,
      currentSql: tab.currentStatement(blocks: sqlBlocksFor(config.engine)),
      lastError: error == null
          ? null
          : [
              'Statement: ${failed!.sql}',
              'Error: ${error.message}',
              if (error.detail case final d? when d.isNotEmpty) 'Detail: $d',
              if (error.hint case final h? when h.isNotEmpty) 'Hint: $h',
            ].join('\n'),
    );
    if (result == null) return;
    final (sql, mode) = result;
    final controller = tab.controller;
    switch (mode) {
      case AiInsertMode.replaceAll:
        controller.text = sql;
      case AiInsertMode.atCursor:
        // Keep it apart from the statement around the cursor.
        final apart =
            controller.selection.isCollapsed &&
            controller.text.trim().isNotEmpty;
        controller.replaceSelection(apart ? '\n$sql\n' : sql);
    }
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _format() {
    // From the saved connection, so it's known while disconnected too.
    final engine = (ref.read(connectionsProvider).value ?? const [])
        .where((c) => c.id == tab.connectionId)
        .firstOrNull
        ?.engine;
    formatCode(
      tab.controller,
      (sql) => formatSql(
        sql,
        // PostgreSQL strings only take backslash escapes as E'...'.
        backslashEscapes:
            engine == DatabaseEngine.mysql ||
            engine == DatabaseEngine.clickhouse,
        hashComments: engine == DatabaseEngine.mysql,
      ),
    );
  }

  /// The table or other object named at [offset] in [line]. Metadata the
  /// name needs that hasn't loaded yet (a schema never opened in the
  /// navigator) is loaded first, so the first Ctrl/Cmd+click works.
  Future<DbObject?> _objectAt(
    String connectionId,
    String line,
    int offset,
  ) async {
    final parts = namePartsAt(line, offset);
    if (parts == null) return null;
    final catalog = ProviderSqlCatalog(ref, connectionId);
    if (resolveObject(catalog, parts) case final object?) return object;
    if (ref.read(sqlDriverProvider(connectionId)) == null) return null;
    try {
      final schemas = await ref.read(schemasProvider(connectionId).future);
      final qualifier = parts.length >= 2
          ? parts[parts.length - 2].name.toLowerCase()
          : null;
      await Future.wait([
        for (final schema in {?catalog.defaultSchema, ...schemas})
          if (qualifier == null || schema.toLowerCase() == qualifier)
            ref.read(objectsProvider((connectionId, schema)).future),
      ]);
    } on Object {
      return null;
    }
    if (!mounted) return null;
    return resolveObject(catalog, parts);
  }

  Future<void> _showHistory() async {
    final sql = await showHistoryDialog(
      context,
      connectionId: tab.connectionId,
    );
    if (sql != null) {
      ref
          .read(workspaceTabsProvider.notifier)
          .open(tab.connectionId, initialText: sql);
    }
  }

  @override
  Widget build(BuildContext context) {
    final keys = ref.watch(keyBindingsProvider);
    final runKey = keys.label(AppShortcut.runStatement);
    final scriptKey = keys.label(AppShortcut.runScript);

    return Actions(
      actions: {
        _RunIntent: CallbackAction<_RunIntent>(
          onInvoke: (intent) => _run(script: intent.script),
        ),
        _CancelIntent: _CancelAction(() => tab),
      },
      child: Shortcuts(
        shortcuts: {
          const SingleActivator(LogicalKeyboardKey.keyX, alt: true):
              const _RunIntent(script: true),
          const SingleActivator(LogicalKeyboardKey.escape):
              const _CancelIntent(),
          ...keys.intents(const {
            AppShortcut.runStatement: _RunIntent(script: false),
            AppShortcut.runScript: _RunIntent(script: true),
          }),
        },
        child: ScriptShortcuts(
          tab: tab,
          child: FormatShortcut(
            onFormat: _format,
            child: ListenableBuilder(
              listenable: tab,
              builder: (context, _) => LayoutBuilder(
                builder: (context, constraints) {
                  const toolbarHeight = 40.0;
                  const dividerHeight = 6.0;
                  final available =
                      constraints.maxHeight - toolbarHeight - dividerHeight;
                  final editorHeight = (available * _editorFraction).clamp(
                    60.0,
                    (available - 60).clamp(60.0, double.infinity),
                  );
                  final toolbar = SizedBox(
                    height: toolbarHeight,
                    child: _Toolbar(
                      tab: tab,
                      runTooltip: 'Run statement ($runKey)',
                      scriptTooltip: 'Run script ($scriptKey)',
                      runKeyText: runKey,
                      onRun: () => _run(script: false),
                      onRunScript: () => _run(script: true),
                      onHistory: _showHistory,
                      onAskAi: _askAi,
                      onFormat: _format,
                    ),
                  );
                  final editor = Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onFocusChange: (f) => setState(() => _editorFocused = f),
                    child: SqlEditor(
                      controller: tab.controller,
                      completion: _completion,
                      objectAt: (line, offset) =>
                          _objectAt(tab.connectionId, line, offset),
                      onOpenObject: (object) => ref
                          .read(workspaceTabsProvider.notifier)
                          .openInspector(tab.connectionId, object),
                    ),
                  );
                  // Typing on a phone: the editor gets the room above the
                  // keyboard, with the key bar; results return after.
                  if (keyBarSupported &&
                      _editorFocused &&
                      MediaQuery.viewInsetsOf(context).bottom > 0) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        toolbar,
                        Expanded(child: editor),
                        EditorKeyBar(
                          controller: tab.controller,
                          tokens: sqlKeyBarTokens,
                          onRun: tab.running ? null : () => _run(script: false),
                        ),
                      ],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      toolbar,
                      SizedBox(height: editorHeight, child: editor),
                      HorizontalSplitter(
                        onDragUpdate: (dy) => setState(() {
                          _editorFraction = ((editorHeight + dy) / available)
                              .clamp(0.1, 0.9);
                        }),
                      ),
                      Expanded(child: ResultsView(tab: tab)),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Draggable divider between an editor and its results.
class HorizontalSplitter extends StatefulWidget {
  const HorizontalSplitter({super.key, required this.onDragUpdate});

  final ValueChanged<double> onDragUpdate;

  @override
  State<HorizontalSplitter> createState() => _HorizontalSplitterState();
}

class _HorizontalSplitterState extends State<HorizontalSplitter> {
  bool _isHovered = false;
  bool _isDragging = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final highlighted = _isHovered || _isDragging;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragStart: (_) => setState(() => _isDragging = true),
        onVerticalDragEnd: (_) => setState(() => _isDragging = false),
        onVerticalDragCancel: () => setState(() => _isDragging = false),
        onVerticalDragUpdate: (d) => widget.onDragUpdate(d.delta.dy),
        child: SizedBox(
          height: 8,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                height: highlighted ? 2 : 1,
                color: highlighted ? scheme.primary : scheme.outlineVariant,
              ),
              if (highlighted)
                Container(
                  width: 32,
                  height: 4,
                  decoration: BoxDecoration(
                    color: scheme.primary,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Toolbar extends ConsumerWidget {
  const _Toolbar({
    required this.tab,
    required this.runTooltip,
    required this.scriptTooltip,
    required this.runKeyText,
    required this.onRun,
    required this.onRunScript,
    required this.onHistory,
    required this.onAskAi,
    required this.onFormat,
  });

  final EditorTab tab;
  final String runTooltip;
  final String scriptTooltip;
  final String runKeyText;
  final VoidCallback onRun;
  final VoidCallback onRunScript;
  final VoidCallback onHistory;
  final VoidCallback onAskAi;
  final VoidCallback onFormat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final connections = ref.watch(connectionsProvider).value ?? const [];
    final hasConnection = connections.any((c) => c.id == tab.connectionId);

    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          // Production connections get a strip in their tag color.
          top: switch (connections
              .where((c) => c.id == tab.connectionId)
              .firstOrNull) {
            final c? when isProduction(c) => BorderSide(
              color: Color(c.color),
              width: 2,
            ),
            _ => BorderSide.none,
          },
          bottom: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      child: Row(
        children: [
          // Prominent Run Button
          Tooltip(
            message: runTooltip,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF10B981),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                visualDensity: VisualDensity.compact,
              ),
              icon: tab.running
                  ? const SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.play_arrow_rounded, size: 16),
              label: Text(
                'Run ($runKeyText)',
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 12,
                ),
              ),
              onPressed: tab.running ? null : onRun,
            ),
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: scriptTooltip,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.playlist_play_rounded, size: 16),
              label: const Text('Script', style: TextStyle(fontSize: 12)),
              onPressed: tab.running ? null : onRunScript,
            ),
          ),
          if (tab.running) ...[
            const SizedBox(width: 6),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.errorContainer,
                foregroundColor: scheme.onErrorContainer,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                visualDensity: VisualDensity.compact,
              ),
              icon: tab.cancelling
                  ? const SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.stop_rounded, size: 16),
              label: Text(
                tab.cancelling ? 'Cancelling…' : 'Cancel (Esc)',
                style: const TextStyle(fontSize: 12),
              ),
              onPressed: tab.cancelling ? null : tab.cancel,
            ),
          ],
          const SizedBox(width: 8),
          SizedBox(
            height: 18,
            child: VerticalDivider(color: scheme.outlineVariant),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: 'Query history',
            icon: const Icon(Icons.history_rounded, size: 18),
            onPressed: onHistory,
          ),
          FormatButton(onPressed: onFormat),
          ScriptMenu(tab: tab),
          // Icon only on phones, where the toolbar is tight.
          if (MediaQuery.sizeOf(context).width < 600)
            IconButton(
              tooltip: 'Ask AI',
              icon: const Icon(Icons.auto_awesome_outlined, size: 18),
              onPressed: tab.running ? null : onAskAi,
            )
          else
            Tooltip(
              message: 'Write SQL from a description',
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                label: const Text('Ask AI', style: TextStyle(fontSize: 12)),
                onPressed: tab.running ? null : onAskAi,
              ),
            ),
          const Spacer(),
          ConnectionGuardBadge(
            config: connections
                .where((c) => c.id == tab.connectionId)
                .firstOrNull,
          ),

          // Target Connection Dropdown Pill
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: scheme.surfaceContainer,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                isDense: true,
                value: hasConnection ? tab.connectionId : null,
                hint: Text(
                  'Select connection',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                icon: const Icon(Icons.arrow_drop_down, size: 18),
                items: [
                  for (final c in connections)
                    DropdownMenuItem(
                      value: c.id,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: Color(c.color),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            c.name,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
                onChanged: tab.running ? null : (id) => tab.connectionId = id!,
              ),
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }
}

/// re_editor binds Ctrl/Cmd+Enter to "new line"; free those keys for running
/// queries.
class _SqlEditorShortcuts extends DefaultCodeShortcutsActivatorsBuilder {
  const _SqlEditorShortcuts();

  @override
  List<ShortcutActivator>? build(CodeShortcutType type) {
    if (type == CodeShortcutType.newLine) {
      return const [
        SingleActivator(LogicalKeyboardKey.enter),
        SingleActivator(LogicalKeyboardKey.enter, shift: true),
        SingleActivator(LogicalKeyboardKey.numpadEnter),
        SingleActivator(LogicalKeyboardKey.numpadEnter, shift: true),
      ];
    }
    if (type == CodeShortcutType.replace &&
        defaultTargetPlatform != TargetPlatform.macOS) {
      // Ctrl+H as in most IDEs, besides re_editor's Ctrl+Alt+F.
      return [
        ...?super.build(type),
        const SingleActivator(LogicalKeyboardKey.keyH, control: true),
      ];
    }
    return super.build(type);
  }
}

/// SQL code editor with Postgres highlighting. Also used read-only for DDL.
class SqlEditor extends StatefulWidget {
  const SqlEditor({
    super.key,
    required this.controller,
    this.readOnly = false,
    this.completion,
    this.languageName = 'pgsql',
    this.language,
    this.objectAt,
    this.onOpenObject,
  });

  final CodeLineEditingController controller;
  final bool readOnly;

  /// The database object named at [offset] in [line], for Ctrl/Cmd+click,
  /// Ctrl/Cmd+hover links and the context menu's Open action; null for no
  /// object links.
  final Future<DbObject?> Function(String line, int offset)? objectAt;
  final ValueChanged<DbObject>? onOpenObject;

  /// Highlighting; PostgreSQL SQL when [language] is null.
  final String languageName;
  final Mode? language;

  /// Autocomplete source; none for read-only views.
  final CodeAutocompletePromptsBuilder? completion;

  @override
  State<SqlEditor> createState() => _SqlEditorState();
}

/// A name shown as a link: where it is in the text, the object it opens,
/// and its box in the editor's coordinates.
typedef _ObjectLink = ({
  int line,
  (int, int) range,
  DbObject object,
  Rect rect,
});

class _SqlEditorState extends State<SqlEditor> {
  final _stackKey = GlobalKey();

  /// The mouse, in global coordinates, while it's over the editor.
  Offset? _pointer;
  _ObjectLink? _link;

  /// Bumped on every new lookup, so a slow one can't show a stale link.
  int _lookup = 0;

  bool get _linking => widget.objectAt != null && widget.onOpenObject != null;

  static bool get _modifierPressed {
    final keyboard = HardwareKeyboard.instance;
    return keyboard.isControlPressed || keyboard.isMetaPressed;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    widget.controller.addListener(_clearLink);
  }

  @override
  void didUpdateWidget(SqlEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_clearLink);
      widget.controller.addListener(_clearLink);
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    widget.controller.removeListener(_clearLink);
    super.dispose();
  }

  Future<DbObject?> _objectAt(CodeLinePosition position) async {
    final objectAt = widget.objectAt;
    if (objectAt == null || widget.onOpenObject == null) return null;
    final lines = widget.controller.codeLines;
    if (position.index >= lines.length) return null;
    return objectAt(lines[position.index].text, position.offset);
  }

  /// Pressing or releasing Ctrl/Cmd shows or hides the link under the
  /// mouse.
  bool _onKey(KeyEvent event) {
    if (_linking && _pointer != null) _updateLink();
    return false;
  }

  void _clearLink() {
    _lookup++;
    if (_link != null && mounted) setState(() => _link = null);
  }

  /// Underlines the table or other object name under the mouse while
  /// Ctrl/Cmd is held.
  Future<void> _updateLink() async {
    final pointer = _pointer;
    final hit = pointer == null || !_modifierPressed
        ? null
        : _codeHitAt(context, pointer);
    final lines = widget.controller.codeLines;
    if (hit == null || hit.position.index >= lines.length) return _clearLink();
    final position = hit.position;
    final range = nameRangeAt(lines[position.index].text, position.offset);
    if (range == null) return _clearLink();
    if (_link case final link?
        when link.line == position.index && link.range == range) {
      return;
    }

    final lookup = ++_lookup;
    final object = await _objectAt(position);
    if (!mounted || lookup != _lookup) return;
    final stack = _stackKey.currentContext?.findRenderObject();
    Offset? at(int offset, {required bool bottom}) {
      try {
        final global = hit.render.calculateTextPositionScreenOffset(
          CodeLinePosition(index: position.index, offset: offset),
          bottom,
        );
        return global is Offset && stack is RenderBox
            ? stack.globalToLocal(global)
            : null;
      } on NoSuchMethodError {
        return null;
      }
    }

    final topLeft = at(range.$1, bottom: false);
    final bottomRight = at(range.$2, bottom: true);
    if (object == null || topLeft == null || bottomRight == null) {
      return _clearLink();
    }
    setState(() {
      _link = (
        line: position.index,
        range: range,
        object: object,
        rect: Rect.fromPoints(topLeft, bottomRight),
      );
    });
  }

  /// Ctrl/Cmd+click opens the object: the one the link shows, else the
  /// one at the caret, which the click has moved by the time the event's
  /// gestures finish.
  void _onPointerUp(PointerUpEvent event) {
    if (!_modifierPressed) return;
    if (_link case final link?) {
      _clearLink();
      widget.onOpenObject?.call(link.object);
      return;
    }
    Future.microtask(() async {
      final selection = widget.controller.selection;
      if (!selection.isCollapsed) return;
      final object = await _objectAt(
        CodeLinePosition(
          index: selection.extentIndex,
          offset: selection.extentOffset,
        ),
      );
      if (object != null && mounted) widget.onOpenObject?.call(object);
    });
  }

  static bool get _isMobile =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  /// Touch selection toolbar: the platform's Cut/Copy/Paste/Select all bar.
  Widget _mobileToolbar({
    required BuildContext context,
    required TextSelectionToolbarAnchors anchors,
    required CodeLineEditingController controller,
    required VoidCallback onDismiss,
    required VoidCallback onRefresh,
  }) {
    final hasSelection = !controller.selection.isCollapsed;
    final editable = !widget.readOnly;
    VoidCallback run(VoidCallback action) => () {
      action();
      onDismiss();
    };
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: anchors,
      buttonItems: [
        if (editable && hasSelection)
          ContextMenuButtonItem(
            type: ContextMenuButtonType.cut,
            onPressed: run(controller.cut),
          ),
        if (hasSelection)
          ContextMenuButtonItem(
            type: ContextMenuButtonType.copy,
            onPressed: run(controller.copy),
          ),
        if (editable)
          ContextMenuButtonItem(
            type: ContextMenuButtonType.paste,
            onPressed: run(controller.paste),
          ),
        ContextMenuButtonItem(
          type: ContextMenuButtonType.selectAll,
          // Keeps the toolbar up so the selection can be copied next.
          onPressed: () {
            controller.selectAll();
            onRefresh();
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final readOnly = widget.readOnly;
    final languageName = widget.languageName;
    final language = widget.language;
    final theme = Theme.of(context);
    final codeTheme =
        theme.extension<SqlCodeTheme>()?.styles ??
        (theme.brightness == Brightness.dark
            ? atomOneDarkTheme
            : atomOneLightTheme);
    final editor = CodeEditor(
      controller: controller,
      autofocus: !readOnly,
      readOnly: readOnly,
      showCursorWhenReadOnly: false,
      wordWrap: false,
      shortcutsActivatorsBuilder: const _SqlEditorShortcuts(),
      findBuilder: (context, controller, readOnly) =>
          CodeFindPanel(controller: controller, readOnly: readOnly),
      // Ctrl/Cmd+/ toggles line comments; MongoDB scripts are JavaScript.
      commentFormatter: DefaultCodeCommentFormatter(
        singleLinePrefix: languageName == 'javascript' ? '//' : '--',
        multiLinePrefix: '/*',
        multiLineSuffix: '*/',
      ),
      // A modal menu would steal focus from the touch selection handles.
      toolbarController: _isMobile
          ? MobileSelectionToolbarController(builder: _mobileToolbar)
          : _SqlContextMenu(this),
      style: CodeEditorStyle(
        fontSize: 14,
        fontFamily: monoFontFamily,
        fontFamilyFallback: monoFontFallback,
        backgroundColor: theme.colorScheme.surface,
        codeTheme: CodeHighlightTheme(
          languages: {
            languageName: CodeHighlightThemeMode(mode: language ?? langPgsql),
          },
          theme: codeTheme,
        ),
      ),
      indicatorBuilder:
          (context, editingController, chunkController, notifier) {
            return Row(
              children: [
                DefaultCodeLineNumber(
                  controller: editingController,
                  notifier: notifier,
                ),
                DefaultCodeChunkIndicator(
                  width: 16,
                  controller: chunkController,
                  notifier: notifier,
                ),
              ],
            );
          },
    );
    final link = _link;
    final linked = !_linking
        ? editor
        : Listener(
            onPointerUp: _onPointerUp,
            // Scrolling moves the text away from the underline.
            onPointerSignal: (_) => _clearLink(),
            child: MouseRegion(
              onHover: (event) {
                _pointer = event.position;
                _updateLink();
              },
              onExit: (_) {
                _pointer = null;
                _clearLink();
              },
              child: Stack(
                key: _stackKey,
                children: [
                  editor,
                  if (link != null) ...[
                    Positioned(
                      left: link.rect.left,
                      width: link.rect.width,
                      top: link.rect.bottom - 3,
                      height: 1.5,
                      child: IgnorePointer(
                        child: ColoredBox(color: theme.colorScheme.primary),
                      ),
                    ),
                    // On top of the editor's text cursor; translucent, so
                    // the click still reaches the editor.
                    Positioned.fromRect(
                      rect: link.rect,
                      child: const MouseRegion(
                        cursor: SystemMouseCursors.click,
                        hitTestBehavior: HitTestBehavior.translucent,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
    final keyed = _isMobile ? _MobileKeys(editor: this, child: linked) : linked;
    final completion = widget.completion;
    if (completion == null || readOnly) return keyed;
    return CodeAutocomplete(
      viewBuilder: (context, notifier, onSelected) => SqlCompletionList(
        notifier: notifier,
        onSelected: onSelected,
        maxWidth: MediaQuery.sizeOf(context).width - 16,
      ),
      promptsBuilder: completion,
      child: keyed,
    );
  }
}

/// Hardware keyboard keys on Android/iOS, where re_editor binds no
/// shortcuts: arrows, Home/End, Page Up/Down (with Shift to select), and
/// select all, cut, copy, paste, undo, redo.
class _MobileKeys extends StatelessWidget {
  const _MobileKeys({required this.editor, required this.child});

  final _SqlEditorState editor;
  final Widget child;

  static const _builder = _SqlEditorShortcuts();

  @override
  Widget build(BuildContext context) {
    final c = editor.widget.controller;
    final editable = !editor.widget.readOnly;
    final actions = <CodeShortcutType, VoidCallback>{
      CodeShortcutType.cursorMoveUp: () => c.moveCursor(AxisDirection.up),
      CodeShortcutType.cursorMoveDown: () => c.moveCursor(AxisDirection.down),
      CodeShortcutType.cursorMoveForward: () =>
          c.moveCursor(AxisDirection.right),
      CodeShortcutType.cursorMoveBackward: () =>
          c.moveCursor(AxisDirection.left),
      CodeShortcutType.cursorMoveLineStart: c.moveCursorToLineStart,
      CodeShortcutType.cursorMoveLineEnd: c.moveCursorToLineEnd,
      CodeShortcutType.cursorMovePageStart: c.moveCursorToPageStart,
      CodeShortcutType.cursorMovePageEnd: c.moveCursorToPageEnd,
      CodeShortcutType.cursorMovePageUp: c.moveCursorToPageUp,
      CodeShortcutType.cursorMovePageDown: c.moveCursorToPageDown,
      CodeShortcutType.cursorMoveWordBoundaryForward:
          c.moveCursorToWordBoundaryForward,
      CodeShortcutType.cursorMoveWordBoundaryBackward:
          c.moveCursorToWordBoundaryBackward,
      CodeShortcutType.selectionExtendUp: () =>
          c.extendSelection(AxisDirection.up),
      CodeShortcutType.selectionExtendDown: () =>
          c.extendSelection(AxisDirection.down),
      CodeShortcutType.selectionExtendForward: () =>
          c.extendSelection(AxisDirection.right),
      CodeShortcutType.selectionExtendBackward: () =>
          c.extendSelection(AxisDirection.left),
      CodeShortcutType.selectionExtendLineStart: c.extendSelectionToLineStart,
      CodeShortcutType.selectionExtendLineEnd: c.extendSelectionToLineEnd,
      CodeShortcutType.selectionExtendPageStart: c.extendSelectionToPageStart,
      CodeShortcutType.selectionExtendPageEnd: c.extendSelectionToPageEnd,
      CodeShortcutType.selectionExtendWordBoundaryForward:
          c.extendSelectionToWordBoundaryForward,
      CodeShortcutType.selectionExtendWordBoundaryBackward:
          c.extendSelectionToWordBoundaryBackward,
      CodeShortcutType.selectAll: c.selectAll,
      CodeShortcutType.copy: c.copy,
      if (editable) ...{
        CodeShortcutType.cut: c.cut,
        CodeShortcutType.paste: c.paste,
        CodeShortcutType.undo: c.undo,
        CodeShortcutType.redo: c.redo,
      },
    };
    return Shortcuts(
      shortcuts: {
        for (final MapEntry(key: type) in actions.entries)
          for (final activator in _builder.build(type) ?? const [])
            activator: _MobileKeyIntent(type),
      },
      child: Actions(
        actions: {
          _MobileKeyIntent: CallbackAction<_MobileKeyIntent>(
            onInvoke: (intent) {
              if (c.isComposing) return null;
              // Up/Down move through an open completion list instead.
              final original = kCodeShortcutIntents[intent.type]!;
              final popup = Actions.maybeFind(context, intent: original);
              if (popup != null &&
                  popup.isActionEnabled &&
                  popup.consumesKey(original)) {
                Actions.invoke(context, original);
                return null;
              }
              actions[intent.type]!();
              return null;
            },
          ),
        },
        child: child,
      ),
    );
  }
}

class _MobileKeyIntent extends Intent {
  const _MobileKeyIntent(this.type);

  final CodeShortcutType type;
}

/// Right-click menu: Open for a table or view name under the pointer,
/// then the usual editing actions.
class _SqlContextMenu implements SelectionToolbarController {
  const _SqlContextMenu(this.editor);

  final _SqlEditorState editor;

  @override
  Future<void> show({
    required BuildContext context,
    required CodeLineEditingController controller,
    required TextSelectionToolbarAnchors anchors,
    Rect? renderRect,
    required LayerLink layerLink,
    required ValueNotifier<bool> visibility,
  }) async {
    final at = anchors.primaryAnchor;
    final position = _codeHitAt(context, at)?.position;
    final object = position == null ? null : await editor._objectAt(position);
    if (!context.mounted) return;
    final hasSelection = !controller.selection.isCollapsed;
    final editable = !editor.widget.readOnly;
    final onOpenObject = editor.widget.onOpenObject;
    await showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        if (object != null) ...[
          PopupMenuItem(
            value: () => onOpenObject?.call(object),
            child: Text(
              'Open ${object.kind.label.toLowerCase()} ${object.name}',
            ),
          ),
          const PopupMenuDivider(),
        ],
        if (editable)
          PopupMenuItem(
            enabled: hasSelection,
            value: controller.cut,
            child: const Text('Cut'),
          ),
        PopupMenuItem(
          enabled: hasSelection,
          value: controller.copy,
          child: const Text('Copy'),
        ),
        if (editable)
          PopupMenuItem(value: controller.paste, child: const Text('Paste')),
        PopupMenuItem(
          value: controller.selectAll,
          child: const Text('Select all'),
        ),
      ],
    ).then((action) => action?.call());
  }

  @override
  void hide(BuildContext context) {}
}

/// The text position under the global point [at], and the editor's render
/// object. A right-click or a hover doesn't move the caret, and re_editor
/// keeps its hit-testing on a private render object, so its public
/// calculateTextPosition is called dynamically on whatever was hit.
({dynamic render, CodeLinePosition position})? _codeHitAt(
  BuildContext context,
  Offset at,
) {
  final result = HitTestResult();
  WidgetsBinding.instance.hitTestInView(result, at, View.of(context).viewId);
  for (final entry in result.path) {
    final target = entry.target;
    if (target is! RenderBox || !target.attached) continue;
    try {
      final position = (target as dynamic).calculateTextPosition(
        target.globalToLocal(at),
      );
      if (position is CodeLinePosition) {
        return (render: target, position: position);
      }
    } on NoSuchMethodError {
      continue;
    }
  }
  return null;
}
