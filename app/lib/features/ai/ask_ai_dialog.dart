import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ai/ai_chat.dart';
import '../../ai/ai_client.dart';
import '../../ai/ai_settings.dart';
import '../../ai/mongo_assistant.dart';
import '../../ai/sql_assistant.dart';
import '../../app/theme.dart';
import '../../drivers/driver.dart';
import '../../state/providers.dart';
import 'ai_settings_dialog.dart';

/// How to put generated SQL into the editor.
enum AiInsertMode { atCursor, replaceAll }

/// Asks the model for a query: the request, and the current query and last
/// error when the user includes them.
typedef _Suggest = Future<SqlSuggestion> Function(
  AiClient client,
  String instruction,
  String? current,
  String? error,
  List<AiTurn> history,
);

/// Asks the configured AI provider for SQL. Returns the SQL to insert and
/// where, or null. The SQL is never run from here.
Future<(String sql, AiInsertMode mode)?> showAskAiDialog(
  BuildContext context, {
  required String connectionId,
  required DatabaseEngine engine,
  required AiChat chat,
  String? defaultSchema,
  String? currentSql,
  String? lastError,
}) {
  return showDialog<(String, AiInsertMode)>(
    context: context,
    builder: (_) => Consumer(
      builder: (context, ref, _) => _AskAiDialog(
        language: 'SQL',
        codeLanguage: 'sql',
        example: 'e.g. top 10 customers by order total this year',
        chat: chat,
        currentSql: currentSql,
        lastError: lastError,
        suggest: (client, instruction, current, error, history) =>
            SqlAssistant(
              client,
              _ProviderSchemaSource(ref, connectionId),
            ).suggest(
              SqlRequest(
                instruction: instruction,
                engine: engine,
                defaultSchema: defaultSchema,
                currentSql: current,
                lastError: error,
              ),
              history: history,
            ),
      ),
    ),
  );
}

/// Like [showAskAiDialog], for mongosh-style statements in [database].
Future<(String query, AiInsertMode mode)?> showAskMongoAiDialog(
  BuildContext context, {
  required String connectionId,
  required String database,
  required AiChat chat,
  String? currentQuery,
  String? lastError,
}) {
  return showDialog<(String, AiInsertMode)>(
    context: context,
    builder: (_) => Consumer(
      builder: (context, ref, _) => _AskAiDialog(
        language: 'query',
        codeLanguage: 'javascript',
        example: 'e.g. 20 newest orders over 100 with their customer',
        chat: chat,
        currentSql: currentQuery,
        lastError: lastError,
        suggest: (client, instruction, current, error, history) =>
            MongoAssistant(
              client,
              _ProviderMongoSchemaSource(ref, connectionId, database),
            ).suggest(
              MongoRequest(
                instruction: instruction,
                database: database,
                currentQuery: current,
                lastError: error,
              ),
              history: history,
            ),
      ),
    ),
  );
}

/// Collections and sampled field names through the cached providers the
/// navigator and autocomplete share.
class _ProviderMongoSchemaSource implements MongoSchemaSource {
  _ProviderMongoSchemaSource(this._ref, this._connectionId, this._database);

  final WidgetRef _ref;
  final String _connectionId;
  final String _database;

  @override
  Future<List<String>> collections() async => [
    for (final c in await _ref.read(
      collectionsProvider((_connectionId, _database)).future,
    ))
      c.name,
  ];

  @override
  Future<List<String>> fields(String collection) => _ref.read(
    collectionFieldsProvider((_connectionId, _database, collection)).future,
  );
}

/// Schema metadata through the cached providers the navigator and
/// autocomplete share.
class _ProviderSchemaSource implements SchemaSource {
  _ProviderSchemaSource(this._ref, this._connectionId);

  final WidgetRef _ref;
  final String _connectionId;

  @override
  Future<List<String>> schemas() =>
      _ref.read(schemasProvider(_connectionId).future);

  @override
  Future<List<DbObject>> objects(String schema) =>
      _ref.read(objectsProvider((_connectionId, schema)).future);

  @override
  Future<List<ColumnInfo>> columns(String schema, String object) =>
      _ref.read(columnsProvider((_connectionId, schema, object)).future);
}

class _AskAiDialog extends ConsumerStatefulWidget {
  const _AskAiDialog({
    required this.language,
    required this.codeLanguage,
    required this.example,
    required this.chat,
    required this.suggest,
    this.currentSql,
    this.lastError,
  });

  /// What is generated, for labels: "SQL" or "query".
  final String language;

  /// Code block language of replies: `sql` or `javascript`.
  final String codeLanguage;

  /// The editor tab's conversation, added to by each answer.
  final AiChat chat;

  /// Hint text for the request field.
  final String example;
  final _Suggest suggest;
  final String? currentSql;
  final String? lastError;

  @override
  ConsumerState<_AskAiDialog> createState() => _AskAiDialogState();
}

class _AskAiDialogState extends ConsumerState<_AskAiDialog> {
  final _instruction = TextEditingController();
  final _scroll = ScrollController();
  // Off until chosen: the query and error can hold data values (literals,
  // a duplicate key), which would then go to the provider.
  bool _useCurrentSql = false;
  bool _useLastError = false;

  bool _busy = false;
  String? _error;

  /// The answer Copy / Replace / Insert use; the latest when null.
  int? _selected;

  /// Ignores replies to a request the user has since replaced.
  int _generation = 0;

  AiChat get _chat => widget.chat;
  bool get _hasCurrentSql => widget.currentSql?.trim().isNotEmpty ?? false;
  bool get _hasLastError => widget.lastError?.trim().isNotEmpty ?? false;

  AiExchange? get _selectedExchange {
    final exchanges = _chat.exchanges;
    if (exchanges.isEmpty) return null;
    final i = _selected;
    return i != null && i < exchanges.length ? exchanges[i] : exchanges.last;
  }

  @override
  void initState() {
    super.initState();
    _scrollToEnd();
  }

  @override
  void dispose() {
    _generation++;
    _instruction.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _generate() async {
    var instruction = _instruction.text.trim();
    final fixing = _useLastError && _hasLastError;
    if (instruction.isEmpty && fixing) instruction = 'Fix the query.';
    if (instruction.isEmpty || _busy) return;

    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    final client = await ref.read(aiSettingsProvider.notifier).client();
    if (client == null || !mounted) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    try {
      final suggestion = await widget.suggest(
        client,
        instruction,
        _useCurrentSql || fixing ? widget.currentSql : null,
        fixing ? widget.lastError : null,
        _chat.history(widget.codeLanguage),
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _chat.add(AiExchange(request: instruction, suggestion: suggestion));
        _selected = null;
        _instruction.clear();
        // The query and error were for this request; follow-ups build on
        // the answer instead.
        _useCurrentSql = false;
        _useLastError = false;
      });
      _scrollToEnd();
    } on AiException catch (e) {
      if (mounted && generation == _generation) {
        setState(() => _error = e.message);
      }
    } on DriverException catch (e) {
      if (mounted && generation == _generation) {
        setState(() => _error = 'Could not read the schema: ${e.message}');
      }
    } catch (e) {
      if (mounted && generation == _generation) {
        setState(() => _error = '$e');
      }
    } finally {
      client.close();
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
      }
    }
  }

  void _clear() => setState(() {
    _chat.clear();
    _selected = null;
    _error = null;
  });

  void _finish(AiInsertMode mode) {
    final sql = _selectedExchange?.suggestion.sql;
    if (sql == null || sql.isEmpty) return;
    Navigator.of(context).pop((sql, mode));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final settings = ref.watch(aiSettingsProvider);
    final exchanges = _chat.exchanges;
    final selected = _selectedExchange;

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
              Icons.auto_awesome_outlined,
              size: 18,
              color: scheme.primary,
            ),
          ),
          const SizedBox(width: 10),
          const Expanded(child: Text('Ask AI')),
          if (settings != null)
            Flexible(
              child: Text(
                settings.label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
          IconButton(
            tooltip: 'Clear chat',
            icon: const Icon(Icons.delete_sweep_outlined, size: 18),
            onPressed: _busy || exchanges.isEmpty ? null : _clear,
          ),
          IconButton(
            tooltip: 'AI settings',
            icon: const Icon(Icons.settings_outlined, size: 18),
            onPressed: _busy ? null : () => showAiSettingsDialog(context),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      content: SizedBox(
        width: 680,
        child: settings == null
            ? _SetupPrompt(onSetup: () => showAiSettingsDialog(context))
            : SingleChildScrollView(
                controller: _scroll,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, exchange) in exchanges.indexed)
                      _ExchangeView(
                        exchange: exchange,
                        selected:
                            exchanges.length > 1 &&
                            identical(exchange, selected),
                        onSelect: () => setState(() => _selected = i),
                      ),
                    TextField(
                      controller: _instruction,
                      autofocus: true,
                      enabled: !_busy,
                      minLines: 1,
                      maxLines: 4,
                      keyboardType: TextInputType.text,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _generate(),
                      decoration: InputDecoration(
                        hintText: _useLastError && _hasLastError
                            ? 'Describe the fix, or leave empty to fix the error'
                            : exchanges.isEmpty
                            ? widget.example
                            : 'Ask a follow-up, e.g. only the last 30 days',
                        isDense: true,
                        suffixIcon: IconButton(
                          tooltip: 'Generate (Enter)',
                          icon: _busy
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.send_rounded, size: 18),
                          onPressed: _busy ? null : _generate,
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      children: [
                        if (_hasCurrentSql)
                          FilterChip(
                            label: const Text(
                              'Use current query',
                              style: TextStyle(fontSize: 12),
                            ),
                            selected: _useCurrentSql,
                            onSelected: _busy
                                ? null
                                : (v) => setState(() => _useCurrentSql = v),
                          ),
                        if (_hasLastError)
                          FilterChip(
                            label: const Text(
                              'Fix last error',
                              style: TextStyle(fontSize: 12),
                            ),
                            selected: _useLastError,
                            onSelected: _busy
                                ? null
                                : (v) => setState(() => _useLastError = v),
                          ),
                      ],
                    ),
                    if (_error case final error?) ...[
                      const SizedBox(height: 12),
                      SelectableText(
                        error,
                        style: TextStyle(fontSize: 12, color: scheme.error),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Text(
                      'Sends your request, schema names and this chat\'s '
                      'earlier requests and answers to '
                      '${settings.preset.label}; no row data. The chat keeps '
                      'the last ${AiChat.maxExchanges} answers of this tab, '
                      'in memory only. Review the generated '
                      '${widget.language} before running it.',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        if (selected != null) ...[
          TextButton.icon(
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: const Text('Copy'),
            onPressed: () =>
                Clipboard.setData(ClipboardData(text: selected.suggestion.sql)),
          ),
          OutlinedButton(
            onPressed: () => _finish(AiInsertMode.replaceAll),
            child: const Text('Replace editor'),
          ),
          FilledButton(
            onPressed: () => _finish(AiInsertMode.atCursor),
            child: const Text('Insert'),
          ),
        ],
      ],
    );
  }
}

/// One request of the chat and the query it got. Tapping the query picks
/// it for Copy / Replace / Insert.
class _ExchangeView extends StatelessWidget {
  const _ExchangeView({
    required this.exchange,
    required this.selected,
    required this.onSelect,
  });

  final AiExchange exchange;
  final bool selected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final suggestion = exchange.suggestion;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 520),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: SelectableText(
                exchange.request,
                style: TextStyle(
                  fontSize: 13,
                  color: scheme.onPrimaryContainer,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Material(
            color: scheme.surfaceContainer,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
              side: BorderSide(
                color: selected ? scheme.primary : scheme.outlineVariant,
                width: selected ? 2 : 1,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onSelect,
              child: Container(
                constraints: const BoxConstraints(maxHeight: 240),
                padding: const EdgeInsets.all(10),
                child: SingleChildScrollView(
                  child: Text(
                    suggestion.sql,
                    style: const TextStyle(
                      fontFamily: monoFontFamily,
                      fontFamilyFallback: monoFontFallback,
                      fontSize: 13,
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (suggestion.explanation.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              suggestion.explanation,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }
}

class _SetupPrompt extends StatelessWidget {
  const _SetupPrompt({required this.onSetup});

  final VoidCallback onSetup;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Describe the query you need in plain words and get it written for '
            'this connection. Choose a provider first: OpenAI, Anthropic, '
            'Gemini, OpenRouter, Groq, DeepSeek, or a local model with '
            'Ollama.',
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            icon: const Icon(Icons.settings_outlined, size: 16),
            label: const Text('Set up AI'),
            onPressed: onSetup,
          ),
        ],
      ),
    );
  }
}
