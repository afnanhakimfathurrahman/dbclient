import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show TextEditingController;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:re_editor/re_editor.dart';
import 'package:uuid/uuid.dart';

import '../ai/ai_chat.dart';
import '../data/repositories.dart';
import '../drivers/document.dart';
import '../drivers/driver.dart';
import '../drivers/key_value.dart';
import '../drivers/mongodb/collection_admin.dart';
import '../drivers/mongodb/mongo_js.dart';
import '../drivers/mongodb/mongo_json.dart';
import '../drivers/mongodb/mongo_shell.dart';
import '../drivers/query_guard.dart';
import '../drivers/redis/resp.dart';
import '../drivers/sql_splitter.dart';
import 'cancel_scope.dart';
import 'data_editor.dart';
import 'providers.dart';

/// Outcome of one statement in a run.
class StatementOutcome {
  const StatementOutcome(
    this.sql, {
    this.result,
    this.error,
    this.rowsReleased = false,
  });

  final String sql;
  final QueryResult? result;
  final DriverException? error;

  /// The rows were dropped to save memory (only the newest result sets of a
  /// script keep theirs); [result] keeps the columns and counts.
  final bool rowsReleased;

  /// A copy without its rows.
  StatementOutcome released() {
    final r = result!;
    return StatementOutcome(
      sql,
      result: QueryResult(
        columns: r.columns,
        rows: const [],
        affectedRows: r.affectedRows,
        elapsed: r.elapsed,
        truncated: r.truncated,
      ),
      rowsReleased: true,
    );
  }
}

/// A tab in the workspace: a SQL editor or an object inspector.
sealed class WorkspaceTab extends ChangeNotifier {
  final String id = const Uuid().v4();

  String get title;
  String get connectionId;

  /// Shows a spinner on the tab while true.
  bool get busy;

  /// Operations [cancel] stops.
  final _scopes = <CancelScope>{};

  /// [cancel] was called and running operations are stopping.
  bool get cancelling => _scopes.any((s) => s.cancelled);

  /// Stops the tab's running operations.
  Future<void> cancel() async {
    if (_scopes.isEmpty) return;
    final stopping = [
      for (final s in [..._scopes]) s.cancel(),
    ];
    notifyListeners();
    await Future.wait(stopping);
  }

  /// Runs [body] so that [cancel] can stop it; see [CancelScope].
  Future<T> _cancellable<T>(
    Future<T> Function(CancelScope scope) body, {
    Future<void> Function()? stop,
    Future<void> Function()? onAbandon,
  }) async {
    final scope = CancelScope(stop: stop, onAbandon: onAbandon);
    _scopes.add(scope);
    try {
      return await body(scope);
    } finally {
      scope.end();
      _scopes.remove(scope);
    }
  }

  bool _disposed = false;

  // Async work can finish after its tab was closed; drop those updates.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// A query editor tab that can be saved as a named query in the app or as a
/// file; tracks whether the text changed since then.
sealed class SavableScript extends WorkspaceTab {
  CodeLineEditingController get controller;

  /// Title until the tab is saved, e.g. `Script-3`.
  String get untitled;

  /// File extension for Save as file, without the dot.
  String get fileExtension;

  /// The saved query this tab edits, if any.
  int? get savedQueryId => _savedQueryId;
  int? _savedQueryId;

  /// The file this tab edits, if any; Save writes here when set.
  String? get filePath => _filePath;
  String? _filePath;

  String? _name;
  String get name => _name ?? untitled;

  bool get isSaved => _savedQueryId != null || _filePath != null;

  /// The Ask AI conversation of this tab.
  final aiChat = AiChat();

  /// Edited since it was saved or opened.
  bool get modified => _modified;
  bool _modified = false;

  @override
  String get title => isSaved && _modified ? '$name •' : name;

  CodeLines? _savedLines;

  // Selection changes keep the same CodeLines, so a new instance means an
  // edit. Only the first edit after a save notifies, not every keystroke.
  void _onEdit() {
    if (_modified || identical(controller.codeLines, _savedLines)) return;
    _modified = true;
    notifyListeners();
  }

  void _trackEdits() {
    _savedLines = controller.codeLines;
    controller.addListener(_onEdit);
  }

  /// Records that the current text was saved as [name] to the query
  /// [queryId] or the file [path].
  void markSaved({required String name, int? queryId, String? path}) {
    _name = name;
    _savedQueryId = queryId;
    _filePath = path;
    _savedLines = controller.codeLines;
    _modified = false;
    notifyListeners();
  }

  /// Renames the tab, e.g. after its saved query was renamed.
  void rename(String name) {
    _name = name;
    notifyListeners();
  }
}

/// Inspector for one table, view, materialized view or sequence. Caches the
/// data preview so switching tabs doesn't re-query.
class InspectorTab extends WorkspaceTab {
  InspectorTab({
    required this.connectionId,
    required this.object,
    this.rowLimit = defaultRowLimit,
  });

  @override
  final String connectionId;
  final DbObject object;

  static const defaultRowLimit = 20;
  static const maxRowLimit = 10000;

  /// How many rows the Data tab loads.
  int rowLimit;

  /// The Data tab's WHERE condition (optionally with ORDER BY); empty for
  /// the whole table. See [buildSelectSql].
  String filter = '';

  @override
  String get title =>
      (_editor?.hasChanges ?? false) ? '${object.name} •' : object.name;

  QueryResult? _preview;
  QueryResult? get preview => _preview;

  /// Staged row edits for the preview; null when the data is read-only
  /// (see [readOnlyReason]).
  DataEditController? _editor;
  DataEditController? get editor => _editor;

  /// Why the preview can't be edited, shown in the Data tab.
  String? _readOnlyReason;
  String? get readOnlyReason => _readOnlyReason;

  bool get hasUnsavedChanges => _editor?.hasChanges ?? false;

  void _setEditor(DataEditController? editor) {
    _editor?.removeListener(notifyListeners);
    _editor?.dispose();
    _editor = editor;
    // Re-notify so the tab title shows the unsaved marker.
    editor?.addListener(notifyListeners);
  }

  @override
  void dispose() {
    _setEditor(null);
    super.dispose();
  }

  DriverException? _previewError;
  DriverException? get previewError => _previewError;

  bool _loading = false;
  @override
  bool get busy => _loading;

  bool get previewLoaded => _preview != null || _previewError != null;

  /// Loads the Data tab. [onAbandon] resets the connection if a cancelled
  /// query doesn't stop in time.
  Future<void> loadPreview(
    SqlDriver driver,
    String sql, {
    Future<void> Function()? onAbandon,
  }) async {
    if (_loading) return;
    _loading = true;
    _previewError = null;
    notifyListeners();
    try {
      // The SQL asks for one extra row to tell whether the table has more
      // than [rowLimit]. Fetching it whole and dropping it here, instead of
      // letting the row cap trip, saves the driver a server-side cancel.
      var preview = await _cancellable(
        (scope) => scope.guard(driver.execute(sql, maxRows: rowLimit + 1)),
        stop: driver.cancel,
        onAbandon: onAbandon,
      );
      if (preview.rows.length > rowLimit) {
        preview = QueryResult(
          columns: preview.columns,
          rows: preview.rows.sublist(0, rowLimit),
          affectedRows: preview.affectedRows,
          elapsed: preview.elapsed,
          truncated: true,
        );
      }
      _preview = preview;
      await _prepareEditing(driver, preview);
    } on DriverException catch (e) {
      _previewError = e;
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Rows are edited by primary key, so only tables with one are editable.
  Future<void> _prepareEditing(SqlDriver driver, QueryResult preview) async {
    _setEditor(null);
    if (!object.kind.isTable) {
      _readOnlyReason = '${object.kind.label}s are read-only here';
      return;
    }
    if (driver.config.readOnly) {
      _readOnlyReason = 'Read-only connection';
      return;
    }
    if (!driver.features.contains(SqlFeature.rowEditing)) {
      _readOnlyReason =
          'Read-only: ${driver.config.engine.label} rows are changed with '
          'SQL (e.g. ALTER TABLE … UPDATE)';
      return;
    }
    final List<ColumnInfo> columns;
    try {
      columns = await driver.listColumns(object.schema, object.name);
    } on DriverException catch (e) {
      // The data still shows; only editing is unavailable.
      _readOnlyReason =
          'Read-only: could not read the primary key (${e.message})';
      return;
    }
    final keyNames = {
      for (final c in columns)
        if (c.isPrimaryKey) c.name,
    };
    final keyColumns = [
      for (final (i, c) in preview.columns.indexed)
        if (keyNames.contains(c.name)) i,
    ];
    if (keyNames.isEmpty || keyColumns.length != keyNames.length) {
      _readOnlyReason = 'Read-only: the table has no primary key';
      return;
    }
    _readOnlyReason = null;
    _setEditor(
      DataEditController(
        schema: object.schema,
        table: object.name,
        columns: preview.columns,
        baseRows: preview.rows,
        keyColumns: keyColumns,
        dialect: driver.dialect,
      ),
    );
  }

  bool shows(String connectionId, DbObject other) =>
      this.connectionId == connectionId &&
      object.schema == other.schema &&
      object.name == other.name;
}

enum DocumentQueryMode { find, aggregate }

/// A MongoDB collection: query inputs (kept across tab switches) and the
/// current page of documents.
class CollectionTab extends WorkspaceTab {
  CollectionTab({
    required this.connectionId,
    required this.database,
    required this.info,
    this.limit = InspectorTab.defaultRowLimit,
  });

  @override
  final String connectionId;
  final String database;
  final CollectionInfo info;

  String get collection => info.name;

  @override
  String get title => collection;

  final filter = TextEditingController();
  final projection = TextEditingController();
  final sort = TextEditingController();
  final pipeline = TextEditingController(
    text: '[\n  { \$match: {} },\n  { \$group: { _id: null, count: { \$sum: 1 } } }\n]',
  );

  DocumentQueryMode mode = DocumentQueryMode.find;
  int skip = 0;
  int limit;

  DocumentPage? _page;
  DocumentPage? get page => _page;

  /// Documents matching the filter; null for aggregations or until known.
  int? _total;
  int? get total => _total;

  /// A parse error in the inputs or a server error.
  Object? _error;
  Object? get error => _error;

  bool _loading = false;
  @override
  bool get busy => _loading;

  bool get loaded => _page != null || _error != null;

  /// Filter text [_total] was counted for.
  String? _countedFilter;

  /// Re-runs the query behind [page] without paging; set by each run.
  Stream<Map<String, dynamic>> Function(DocumentDriver driver)? _streamAll;

  /// Every document the last run's query matches, ignoring [skip] and
  /// [limit], streamed from the cursor (e.g. for export). Null before a
  /// successful run.
  Stream<Map<String, dynamic>>? streamAll(DocumentDriver driver) =>
      _streamAll?.call(driver);

  /// Makes the next [run] count again, after documents were added or
  /// removed.
  void recount() => _countedFilter = null;

  /// Runs the current query. [resetSkip] starts again from the first page.
  /// [onAbandon] resets the connection if a cancelled query doesn't stop
  /// in time.
  Future<void> run(
    DocumentDriver driver, {
    bool resetSkip = false,
    Future<void> Function()? onAbandon,
  }) async {
    if (_loading) return;
    if (resetSkip) skip = 0;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      await _cancellable(
        (scope) => _query(driver, scope, resetSkip: resetSkip),
        stop: driver.cancel,
        onAbandon: onAbandon,
      );
    } on FormatException catch (e) {
      _error = e.message;
    } on DriverException catch (e) {
      _error = e;
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  Future<void> _query(
    DocumentDriver driver,
    CancelScope scope, {
    required bool resetSkip,
  }) async {
    _streamAll = null;
    if (mode == DocumentQueryMode.find) {
      final filterDoc = parseMongoDocument(filter.text, what: 'filter');
      final projectionDoc = parseMongoDocument(
        projection.text,
        what: 'projection',
      );
      final sortDoc = parseMongoDocument(sort.text, what: 'sort');
      final page = await scope.guard(
        driver.find(
          database,
          collection,
          filter: filterDoc,
          projection: projectionDoc,
          sort: sortDoc,
          skip: skip,
          limit: limit,
        ),
      );
      _page = page;
      _streamAll = (driver) => driver.findStream(
        database,
        collection,
        filter: filterDoc,
        projection: projectionDoc,
        sort: sortDoc,
      );
      // Counting can scan the collection, so paging through the same
      // filter reuses the last count.
      if (resetSkip || _total == null || _countedFilter != filter.text) {
        _total = await scope.guard(
          driver.count(database, collection, filterDoc),
        );
        _countedFilter = filter.text;
      }
    } else {
      final stages = parseMongo(pipeline.text);
      if (stages is! List || stages.any((s) => s is! Map<String, dynamic>)) {
        throw const FormatException(
          'The pipeline must be an array of stages: [ { \$match: … } ]',
        );
      }
      final pipelineStages = stages.cast<Map<String, dynamic>>();
      _page = await scope.guard(
        driver.aggregate(database, collection, pipelineStages, limit: limit),
      );
      _total = null;
      _streamAll = (driver) =>
          driver.aggregateStream(database, collection, pipelineStages);
    }
  }

  bool shows(String connectionId, String database, String collection) =>
      this.connectionId == connectionId &&
      this.database == database &&
      this.collection == collection;

  @override
  void dispose() {
    for (final c in [filter, projection, sort, pipeline]) {
      c.dispose();
    }
    super.dispose();
  }
}

/// A MongoDB database's collections with their sizes, as Compass lists
/// them; collections can be selected and dropped.
class CollectionsTab extends WorkspaceTab {
  CollectionsTab({required this.connectionId, required this.database});

  @override
  final String connectionId;
  final String database;

  @override
  String get title => database;

  List<CollectionInfo> _collections = const [];
  List<CollectionInfo> get collections => _collections;

  /// Sizes by collection name; filled in after the list loads.
  final stats = <String, CollectionStats>{};

  /// Selected collection names, for dropping several at once.
  final selected = <String>{};

  Object? _error;
  Object? get error => _error;

  bool _loaded = false;
  bool get loaded => _loaded;

  bool _loading = false;
  @override
  bool get busy => _loading;

  bool shows(String connectionId, String database) =>
      this.connectionId == connectionId && this.database == database;

  void toggle(String name, bool on) {
    if (on) {
      selected.add(name);
    } else {
      selected.remove(name);
    }
    notifyListeners();
  }

  /// Selects all of [names], or none if they all are.
  void toggleAll(Iterable<String> names) {
    final list = names.toList();
    if (list.every(selected.contains)) {
      selected.removeAll(list);
    } else {
      selected.addAll(list);
    }
    notifyListeners();
  }

  Future<void> refresh(DocumentDriver driver) async {
    if (_loading) return;
    _loading = true;
    notifyListeners();
    try {
      _collections = await driver.listCollections(database);
      _error = null;
      _loaded = true;
      final names = {for (final c in _collections) c.name};
      selected.retainWhere(names.contains);
      stats.removeWhere((name, _) => !names.contains(name));
      notifyListeners();
      // A few at a time: enough to be quick, not to flood the server.
      final queue = [..._collections];
      Future<void> worker() async {
        while (queue.isNotEmpty) {
          final info = queue.removeLast();
          stats[info.name] = await collectionStats(driver, database, info);
          notifyListeners();
        }
      }

      await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    } on DriverException catch (e) {
      _error = e;
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Takes dropped collections off the list.
  void forget(List<String> names) {
    _collections = [
      for (final c in _collections)
        if (!names.contains(c.name)) c,
    ];
    stats.removeWhere((name, _) => names.contains(name));
    selected.removeAll(names);
    notifyListeners();
  }
}

/// The session manager of a SQL connection: the server's sessions, their
/// locks and who blocks whom, with kill actions.
class SessionsTab extends WorkspaceTab {
  SessionsTab({required this.connectionId});

  @override
  final String connectionId;

  @override
  String get title => 'Sessions';

  List<SessionInfo> _sessions = const [];
  List<SessionInfo> get sessions => _sessions;

  List<LockInfo> _locks = const [];
  List<LockInfo> get locks => _locks;

  Object? _error;
  Object? get error => _error;

  DateTime? _loadedAt;
  DateTime? get loadedAt => _loadedAt;

  bool _loading = false;
  @override
  bool get busy => _loading;

  /// Refresh every few seconds while the tab is shown.
  bool autoRefresh = false;

  /// Sessions others wait for, i.e. holding locks they need.
  Set<String> get blocking => {for (final s in _sessions) ...s.blockedBy};

  Future<void> refresh(SqlDriver driver) async {
    if (_loading) return;
    _loading = true;
    notifyListeners();
    try {
      final sessions = await driver.listSessions();
      final locks = driver.features.contains(SqlFeature.locks)
          ? await driver.listLocks()
          : const <LockInfo>[];
      _sessions = sessions;
      _locks = locks;
      _error = null;
      _loadedAt = DateTime.now();
    } on DriverException catch (e) {
      _error = e;
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Kills session [id] (or only its query), then refreshes.
  Future<void> kill(
    SqlDriver driver,
    String id, {
    bool queryOnly = false,
  }) async {
    await driver.killSession(id, queryOnly: queryOnly);
    // Termination is asynchronous on the server; give it a moment.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await refresh(driver);
  }
}

/// One Redis database: a key browser (pattern scan, selected key's value)
/// and a redis-cli style console.
class RedisTab extends WorkspaceTab {
  RedisTab({required this.connectionId, required this.db});

  @override
  final String connectionId;
  final int db;

  @override
  String get title => 'db$db';

  // Key browser.
  final pattern = TextEditingController(text: '*');
  List<KeyInfo> keys = const [];
  String _cursor = '0';
  bool get scanComplete => _cursor == '0';
  bool _scanned = false;
  bool get scanned => _scanned;
  Object? scanError;

  String? selectedKey;
  KeyData? value;
  Object? valueError;

  // Console.
  bool consoleMode = false;
  final consoleInput = TextEditingController();
  final consoleLog = <(String command, Object? reply)>[];
  final history = <String>[];

  KeyValueDriver? _consoleDriver;
  bool _scanning = false;
  bool _reading = false;
  bool _consoleRunning = false;
  bool get consoleRunning => _consoleRunning;

  @override
  bool get busy => _scanning || _reading || _consoleRunning;

  bool get scanning => _scanning;
  bool get reading => _reading;

  /// Scans from the start, or continues with [more].
  Future<void> scan(KeyValueDriver driver, {bool more = false}) async {
    if (_scanning) return;
    _scanning = true;
    scanError = null;
    notifyListeners();
    try {
      // Browser commands are short and their late replies harmless, so a
      // cancel just stops waiting (no stop: nothing to reset).
      final page = await _cancellable(
        (scope) => scope.guard(
          driver.scan(
            db,
            pattern: pattern.text.trim(),
            cursor: more ? _cursor : '0',
          ),
        ),
      );
      keys = more ? [...keys, ...page.keys] : page.keys;
      _cursor = page.cursor;
      _scanned = true;
    } on DriverException catch (e) {
      scanError = e;
    } finally {
      _scanning = false;
      notifyListeners();
    }
  }

  Future<void> open(KeyValueDriver driver, String key) async {
    selectedKey = key;
    value = null;
    await reloadValue(driver);
  }

  Future<void> reloadValue(KeyValueDriver driver) async {
    final key = selectedKey;
    if (key == null) return;
    _reading = true;
    valueError = null;
    notifyListeners();
    try {
      final data = await _cancellable(
        (scope) => scope.guard(driver.read(db, key)),
      );
      // Ignore a late reply after another key was selected.
      if (selectedKey == key) value = data;
    } on DriverException catch (e) {
      if (selectedKey == key) {
        value = null;
        valueError = e;
      }
    } finally {
      _reading = false;
      notifyListeners();
    }
  }

  /// Drops a key that was deleted or renamed from the list.
  void forgetKey(String key) {
    keys = [
      for (final k in keys)
        if (k.name != key) k,
    ];
    if (selectedKey == key) {
      selectedKey = null;
      value = null;
    }
    notifyListeners();
  }

  Future<void> runConsole(KeyValueDriver driver, String line) async {
    final List<String> args;
    try {
      args = splitRedisCommand(line);
    } on FormatException catch (e) {
      _log(line, RespError('ERR ${e.message}'));
      notifyListeners();
      return;
    }
    if (args.isEmpty) return;
    if (history.isEmpty || history.last != line) history.add(line);
    _consoleRunning = true;
    _consoleDriver = driver;
    notifyListeners();
    Object? reply;
    try {
      reply = await driver.console(db, args);
    } on DriverException catch (e) {
      reply = RespError(e.message);
    } finally {
      _consoleRunning = false;
      _consoleDriver = null;
    }
    _log(line, reply);
    notifyListeners();
  }

  /// Console entries kept; older ones scroll away.
  static const consoleLogLimit = 200;

  void _log(String line, Object? reply) {
    consoleLog.add((line, reply));
    if (consoleLog.length > consoleLogLimit) {
      consoleLog.removeRange(0, consoleLog.length - consoleLogLimit);
    }
    if (history.length > consoleLogLimit) {
      history.removeRange(0, history.length - consoleLogLimit);
    }
  }

  /// Also aborts a console command by dropping its connection.
  @override
  Future<void> cancel() async {
    final console = _consoleDriver;
    await Future.wait([?console?.cancel(), super.cancel()]);
  }

  @override
  void dispose() {
    pattern.dispose();
    consoleInput.dispose();
    super.dispose();
  }
}

/// Outcome of one statement in a MongoDB editor run.
class MongoOutcome {
  const MongoOutcome(this.statement, {this.result, this.error});

  final String statement;
  final MongoShellResult? result;

  /// A parse error ([FormatException] message) or a [DriverException].
  final Object? error;
}

/// A MongoDB query editor for one database: mongosh-style statements
/// (`db.users.find({…})`) and the results of the last run.
class MongoEditorTab extends SavableScript {
  MongoEditorTab({
    required String title,
    required this.connectionId,
    required this._database,
    String initialText = '',
    this.limit = 50,
  }) : untitled = title,
       controller = CodeLineEditingController.fromText(initialText) {
    _trackEdits();
  }

  @override
  final String untitled;
  @override
  String get fileExtension => 'js';
  @override
  final String connectionId;
  @override
  final CodeLineEditingController controller;

  /// Documents shown per cursor result, unless a statement asks for fewer.
  int limit;

  String _database;
  String get database => _database;
  set database(String value) {
    if (value == _database) return;
    _database = value;
    notifyListeners();
  }

  bool _running = false;
  @override
  bool get busy => _running;

  List<MongoOutcome> _outcomes = const [];
  List<MongoOutcome> get outcomes => _outcomes;

  int _selectedOutcome = 0;
  int get selectedOutcome => _selectedOutcome;
  set selectedOutcome(int value) {
    _selectedOutcome = value;
    notifyListeners();
  }

  /// The statement under the cursor, or the selection if any.
  String? currentStatement() {
    final selected = controller.selectedText;
    if (selected.trim().isNotEmpty) return selected;
    final text = controller.text;
    return mongoStatementAt(text, _cursorOffset(text))?.text;
  }

  /// All statements in the selection, or in the whole script.
  List<String> allStatements() {
    final selected = controller.selectedText;
    final source = selected.trim().isNotEmpty ? selected : controller.text;
    return [for (final s in splitMongoScript(source)) s.text];
  }

  int _cursorOffset(String text) =>
      _offsetOf(text, controller.selection.extent);

  int _offsetOf(String text, CodeLinePosition position) {
    final lines = text.split('\n');
    var offset = 0;
    for (var i = 0; i < position.index && i < lines.length; i++) {
      offset += lines[i].length + 1;
    }
    return (offset + position.offset).clamp(0, text.length);
  }

  /// The JavaScript program Run (or Script, with [script]) executes, or
  /// null when the statements are plain mongosh and run one by one; see
  /// [mongoJavaScriptToRun].
  String? javaScriptToRun({required bool script}) {
    final text = controller.text;
    final selection = controller.selection;
    final hasSelection = controller.selectedText.trim().isNotEmpty;
    final a = _offsetOf(text, selection.base);
    final b = _offsetOf(text, selection.extent);
    return mongoJavaScriptToRun(
      text,
      all: script,
      cursor: b,
      selection: hasSelection ? (a < b ? (a, b) : (b, a)) : null,
    );
  }

  /// Runs [statements] in order, stopping at the first error or on
  /// [cancel]. [onAbandon] resets the connection if a cancelled statement
  /// doesn't stop in time.
  Future<void> run(
    List<String> statements,
    DocumentDriver driver, {
    Future<void> Function()? onAbandon,
  }) async {
    if (_running || statements.isEmpty) return;
    _running = true;
    _outcomes = const [];
    _selectedOutcome = 0;
    notifyListeners();
    final outcomes = <MongoOutcome>[];
    try {
      await _cancellable(
        (scope) async {
          for (final statement in statements) {
            if (scope.cancelled) break;
            try {
              final result = await scope.guard(
                runMongoStatement(driver, _database, statement, limit: limit),
              );
              if (result.database case final db?) _database = db;
              outcomes.add(MongoOutcome(statement, result: result));
            } on FormatException catch (e) {
              outcomes.add(MongoOutcome(statement, error: e.message));
              break;
            } on DriverException catch (e) {
              outcomes.add(MongoOutcome(statement, error: e));
              break;
            }
            _outcomes = List.unmodifiable(outcomes);
            notifyListeners();
          }
        },
        stop: driver.cancel,
        onAbandon: onAbandon,
      );
    } finally {
      _finishRun(outcomes);
    }
  }

  /// Runs [program] as JavaScript ([runMongoScript]): each thing it shows
  /// becomes an outcome; an error ends the run.
  Future<void> runJavaScript(
    String program,
    DocumentDriver driver, {
    Future<void> Function()? onAbandon,
  }) async {
    if (_running) return;
    _running = true;
    _outcomes = const [];
    _selectedOutcome = 0;
    notifyListeners();
    final outcomes = <MongoOutcome>[];
    try {
      await _cancellable(
        (scope) async {
          try {
            _database = await scope.guard(
              runMongoScript(
                driver,
                _database,
                program,
                limit: limit,
                isCancelled: () => scope.cancelled,
                onResult: (statement, result) {
                  outcomes.add(MongoOutcome(statement, result: result));
                  _outcomes = List.unmodifiable(outcomes);
                  notifyListeners();
                },
              ),
            );
          } on MongoScriptError catch (e) {
            _database = e.database;
            outcomes.add(MongoOutcome(e.statement, error: e.error));
          } on DriverException catch (e) {
            // Cancelled.
            outcomes.add(MongoOutcome(program.trim(), error: e));
          }
        },
        stop: driver.cancel,
        onAbandon: onAbandon,
      );
    } finally {
      _finishRun(outcomes);
    }
  }

  void _finishRun(List<MongoOutcome> outcomes) {
    _outcomes = List.unmodifiable(outcomes);
    final failed = outcomes.indexWhere((o) => o.error != null);
    final withDocs = outcomes.lastIndexWhere(
      (o) => o.result?.page.documents.isNotEmpty ?? false,
    );
    _selectedOutcome = failed != -1
        ? failed
        : (withDocs != -1 ? withDocs : outcomes.length - 1).clamp(
            0,
            outcomes.length,
          );
    _running = false;
    notifyListeners();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }
}

/// One SQL editor tab: its text, the connection it targets and the results
/// of the last run.
class EditorTab extends SavableScript {
  EditorTab({
    required String title,
    required this._connectionId,
    String initialText = '',
  }) : untitled = title,
       controller = CodeLineEditingController.fromText(initialText) {
    _trackEdits();
  }

  @override
  final String untitled;
  @override
  String get fileExtension => 'sql';
  @override
  final CodeLineEditingController controller;

  String _connectionId;
  @override
  String get connectionId => _connectionId;
  set connectionId(String value) {
    if (value == _connectionId) return;
    _connectionId = value;
    notifyListeners();
  }

  @override
  bool get busy => _running;

  bool _running = false;
  bool get running => _running;

  /// Last values entered for each query parameter, to prefill the next run.
  final Map<String, String> paramValues = {};

  List<StatementOutcome> _outcomes = const [];
  List<StatementOutcome> get outcomes => _outcomes;

  int _selectedOutcome = 0;
  int get selectedOutcome => _selectedOutcome;
  set selectedOutcome(int value) {
    _selectedOutcome = value;
    notifyListeners();
  }

  /// Text of the statement under the cursor, or the selection if any.
  /// [blocks] are the engine's rules for statements that hold semicolons.
  String? currentStatement({SqlBlocks blocks = SqlBlocks.none}) {
    final selected = controller.selectedText;
    if (selected.trim().isNotEmpty) return selected;
    final text = controller.text;
    final statement = statementAt(text, _cursorOffset(text), blocks: blocks);
    return statement?.text;
  }

  /// All statements in the selection, or in the whole script.
  List<String> allStatements({SqlBlocks blocks = SqlBlocks.none}) {
    final selected = controller.selectedText;
    final source = selected.trim().isNotEmpty ? selected : controller.text;
    return [for (final s in splitSql(source, blocks: blocks)) s.text];
  }

  /// Runs [statements] in order, stopping at the first error or on
  /// [cancel]. [onAbandon] resets the connection if a cancelled statement
  /// doesn't stop in time.
  Future<void> run(
    List<String> statements,
    SqlDriver driver,
    HistoryRepository history, {
    Future<void> Function()? onAbandon,
  }) async {
    if (_running || statements.isEmpty) return;
    _running = true;
    _outcomes = const [];
    _selectedOutcome = 0;
    notifyListeners();

    final outcomes = <StatementOutcome>[];
    try {
      await _cancellable(
        (scope) => _runStatements(statements, driver, history, scope, outcomes),
        stop: driver.cancel,
        onAbandon: onAbandon,
      );
    } finally {
      _outcomes = List.unmodifiable(outcomes);
      // Show the last statement that produced rows; otherwise the last one.
      final withRows = outcomes.lastIndexWhere(
        (o) => o.result?.hasResultSet ?? false,
      );
      final failed = outcomes.indexWhere((o) => o.error != null);
      _selectedOutcome = failed != -1
          ? failed
          : (withRows != -1 ? withRows : outcomes.length - 1).clamp(
              0,
              outcomes.length,
            );
      _running = false;
      notifyListeners();
    }
  }

  Future<void> _runStatements(
    List<String> statements,
    SqlDriver driver,
    HistoryRepository history,
    CancelScope scope,
    List<StatementOutcome> outcomes,
  ) async {
    for (final sql in statements) {
      // A cancel between statements skips the rest of the script.
      if (scope.cancelled) break;
      final watch = Stopwatch()..start();
      try {
        final result = await scope.guard(driver.execute(sql));
        outcomes.add(StatementOutcome(sql, result: result));
        releaseOldRows(outcomes);
        await history.add(
          connectionId: connectionId,
          sql: sql,
          duration: result.elapsed,
          rowCount: result.hasResultSet
              ? result.rows.length
              : result.affectedRows,
        );
      } on DriverException catch (e) {
        outcomes.add(StatementOutcome(sql, error: e));
        await history.add(
          connectionId: connectionId,
          sql: sql,
          duration: watch.elapsed,
          error: e.message,
        );
        break; // Stop the script at the first failing statement.
      }
      _outcomes = List.unmodifiable(outcomes);
      notifyListeners();
    }
  }

  /// Result sets of a script that keep their rows; older ones drop them.
  static const keptResultSets = 3;

  @visibleForTesting
  static void releaseOldRows(List<StatementOutcome> outcomes) {
    var kept = 0;
    for (var i = outcomes.length - 1; i >= 0; i--) {
      final o = outcomes[i];
      if (o.rowsReleased || !(o.result?.hasResultSet ?? false)) continue;
      if (++kept > keptResultSets) outcomes[i] = o.released();
    }
  }

  int _cursorOffset(String text) {
    final position = controller.selection.extent;
    final lines = text.split('\n');
    var offset = 0;
    for (var i = 0; i < position.index && i < lines.length; i++) {
      offset += lines[i].length + 1;
    }
    return offset + position.offset;
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }
}

class WorkspaceTabsState {
  const WorkspaceTabsState({this.tabs = const [], this.activeId});

  final List<WorkspaceTab> tabs;
  final String? activeId;

  WorkspaceTab? get active {
    for (final tab in tabs) {
      if (tab.id == activeId) return tab;
    }
    return null;
  }
}

class WorkspaceTabsNotifier extends Notifier<WorkspaceTabsState> {
  int _counter = 0;

  @override
  WorkspaceTabsState build() {
    ref.onDispose(() {
      for (final tab in state.tabs) {
        tab.dispose();
      }
    });
    return const WorkspaceTabsState();
  }

  EditorTab open(String connectionId, {String initialText = ''}) {
    _counter++;
    final tab = EditorTab(
      title: 'Script-$_counter',
      connectionId: connectionId,
      initialText: initialText,
    );
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
    return tab;
  }

  /// Opens a MongoDB query editor on [database], starting with
  /// [initialText] (by default a template querying [collection]).
  MongoEditorTab openMongoEditor(
    String connectionId,
    String database, {
    String? collection,
    String? initialText,
  }) {
    _counter++;
    final tab = MongoEditorTab(
      title: 'Query-$_counter',
      connectionId: connectionId,
      database: database,
      initialText: initialText ?? mongoQueryTemplate(collection),
      limit: ref.read(dataRowLimitProvider),
    );
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
    return tab;
  }

  /// Opens an inspector for [object], or switches to it if already open.
  void openInspector(String connectionId, DbObject object) {
    for (final tab in state.tabs) {
      if (tab is InspectorTab && tab.shows(connectionId, object)) {
        activate(tab.id);
        return;
      }
    }
    final tab = InspectorTab(
      connectionId: connectionId,
      object: object,
      rowLimit: ref.read(dataRowLimitProvider),
    );
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
  }

  /// Opens the session manager of a connection, or switches to it.
  void openSessions(String connectionId) {
    for (final tab in state.tabs) {
      if (tab is SessionsTab && tab.connectionId == connectionId) {
        activate(tab.id);
        return;
      }
    }
    final tab = SessionsTab(connectionId: connectionId);
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
  }

  /// Opens the collections page of a MongoDB database, or switches to it.
  void openCollections(String connectionId, String database) {
    for (final tab in state.tabs) {
      if (tab is CollectionsTab && tab.shows(connectionId, database)) {
        activate(tab.id);
        return;
      }
    }
    final tab = CollectionsTab(connectionId: connectionId, database: database);
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
  }

  /// After collections were dropped: closes their tabs and takes them off
  /// the database's collections page.
  void collectionsDropped(
    String connectionId,
    String database,
    List<String> names,
  ) {
    for (final tab in [...state.tabs]) {
      if (tab is CollectionTab &&
          names.any((name) => tab.shows(connectionId, database, name))) {
        close(tab.id);
      } else if (tab is CollectionsTab && tab.shows(connectionId, database)) {
        tab.forget(names);
      }
    }
  }

  /// Opens a Redis database, or switches to it if already open.
  void openRedis(String connectionId, int db) {
    for (final tab in state.tabs) {
      if (tab is RedisTab && tab.connectionId == connectionId && tab.db == db) {
        activate(tab.id);
        return;
      }
    }
    final tab = RedisTab(connectionId: connectionId, db: db);
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
  }

  /// Opens a collection, or switches to it if already open.
  void openCollection(
    String connectionId,
    String database,
    CollectionInfo info,
  ) {
    for (final tab in state.tabs) {
      if (tab is CollectionTab &&
          tab.shows(connectionId, database, info.name)) {
        activate(tab.id);
        return;
      }
    }
    final tab = CollectionTab(
      connectionId: connectionId,
      database: database,
      info: info,
      limit: ref.read(dataRowLimitProvider),
    );
    state = WorkspaceTabsState(tabs: [...state.tabs, tab], activeId: tab.id);
  }

  void activate(String id) {
    state = WorkspaceTabsState(tabs: state.tabs, activeId: id);
  }

  void close(String id) {
    final index = state.tabs.indexWhere((t) => t.id == id);
    if (index == -1) return;
    final tab = state.tabs[index];
    final remaining = [...state.tabs]..removeAt(index);
    String? activeId = state.activeId;
    if (activeId == id) {
      activeId = remaining.isEmpty
          ? null
          : remaining[(index - 1).clamp(0, remaining.length - 1)].id;
    }
    state = WorkspaceTabsState(tabs: remaining, activeId: activeId);
    tab.cancel();
    tab.dispose();
  }

  /// Closes every tab bound to [connectionId], e.g. after it was deleted.
  void closeForConnection(String connectionId) {
    for (final tab in [...state.tabs]) {
      if (tab.connectionId == connectionId) close(tab.id);
    }
  }
}

final workspaceTabsProvider =
    NotifierProvider<WorkspaceTabsNotifier, WorkspaceTabsState>(
      WorkspaceTabsNotifier.new,
    );
