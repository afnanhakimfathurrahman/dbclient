/// JavaScript in the MongoDB editor: mongosh scripts with constants,
/// functions, loops, `printjson`, `db.getSiblingDB(…)`, `Date.now()`…
///
/// [mongoJavaScriptToRun] decides whether the part of the editor to run
/// needs JavaScript (plain `db.…` statements keep using [runMongoStatement]);
/// [runMongoScript] runs it on [JsInterpreter] with a mongosh-like shell
/// API. Every database call becomes the same command [runMongoStatement]
/// sends, so read-only connections and query cancel work the same.
library;

import 'dart:async';
import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:fixnum/fixnum.dart';
import 'package:mongo_dart/mongo_dart.dart'
    show BsonBinary, JsCode, ObjectId, Timestamp;
import 'package:uuid/uuid.dart';

import '../document.dart';
import '../driver.dart';
import 'js/js_ast.dart';
import 'js/js_builtins.dart';
import 'js/js_interpreter.dart';
import 'js/js_parser.dart';
import 'mongo_json.dart';
import 'mongo_shell.dart';

/// The JavaScript program to run for the editor's [text], or null when the
/// part to run is plain mongosh statements (each run by
/// [runMongoStatement]).
///
/// The part is [selection] (start, end offsets) if given, else the whole
/// text when [all], else the statement at [cursor]. A single statement runs
/// after the top-level declarations (and `use`) above it, so it sees their
/// constants and helpers. The program keeps the text's line numbers: what
/// doesn't run is blanked out.
String? mongoJavaScriptToRun(
  String text, {
  required bool all,
  required int cursor,
  (int, int)? selection,
}) {
  final (start, end) = selection ?? (0, text.length);
  if (all || selection != null) {
    final part = text.substring(start, end);
    if (!_needsJavaScript(part)) return null;
    return selection == null ? text : _keep(text, [(start, end)]);
  }
  final statement = mongoStatementAt(text, cursor);
  if (statement == null || !_needsJavaScript(statement.text)) return null;

  // Parse the whole text; with an error further down, the text up to this
  // statement; failing that, the statement alone.
  JsProgram? program;
  for (final source in [text, text.substring(0, statement.end)]) {
    try {
      program = parseJs(source);
      break;
    } on FormatException {
      continue;
    }
  }
  if (program == null) return _keep(text, [(statement.start, statement.end)]);
  final body = program.body;
  if (body.isEmpty) return null;
  final at = body.lastIndexWhere((s) => s.start <= cursor);
  final current = body[at < 0 ? 0 : at];
  return _keep(text, [
    for (final s in body)
      if (s.end <= current.start && _isSetup(s)) (s.start, s.end),
    (current.start, current.end),
  ]);
}

/// Whether some statement of [part] isn't plain mongosh.
bool _needsJavaScript(String part) {
  for (final s in splitMongoScript(part)) {
    try {
      parseMongoStatement(s.text);
    } on FormatException {
      return true;
    }
  }
  return false;
}

/// Statements a later one may depend on: declarations and `use`.
bool _isSetup(JsStatement s) => switch (s) {
  JsVariableDeclaration() || JsFunctionDeclaration() => true,
  JsExpressionStatement(
    expression: JsCall(callee: JsIdentifier(name: 'use')),
  ) =>
    true,
  _ => false,
};

/// [text] with everything outside [ranges] blanked (line breaks kept).
String _keep(String text, List<(int, int)> ranges) {
  final out = StringBuffer();
  var at = 0;
  for (final (start, end) in ranges) {
    out
      ..write(text.substring(at, start).replaceAll(RegExp(r'[^\n]'), ' '))
      ..write(text.substring(start, end));
    at = end;
  }
  out.write(text.substring(at).replaceAll(RegExp(r'[^\n]'), ' '));
  return out.toString();
}

/// A script failed: [error] is a message or a [DriverException], in
/// [statement] (its source text).
class MongoScriptError implements Exception {
  const MongoScriptError(this.statement, this.error, this.database);

  final String statement;
  final Object error;

  /// The database the script had switched to with `use`.
  final String database;

  @override
  String toString() => '$error';
}

/// Runs [script] as JavaScript in [database]. [onResult] gets, as they
/// come, what the script shows: each `printjson`, printed text, and the
/// value of each top-level expression (a cursor shows its first [limit]
/// documents). Returns the database the script ended in (`use` switches).
/// Throws [MongoScriptError].
Future<String> runMongoScript(
  DocumentDriver driver,
  String database,
  String script, {
  required void Function(String statement, MongoShellResult result) onResult,
  int limit = 50,
  int maxDocuments = 10000,
  bool Function()? isCancelled,
}) async {
  final shell = _Shell(driver, database, limit, maxDocuments, onResult);
  final js = JsInterpreter(isCancelled: isCancelled);
  shell.install(js);
  final JsProgram program;
  try {
    program = parseJs(script);
  } on FormatException catch (e) {
    throw MongoScriptError(
      script.trim(),
      'SyntaxError: ${e.message}',
      database,
    );
  }
  js.begin(program);
  for (final statement in program.body) {
    shell.startStatement(script.substring(statement.start, statement.end));
    try {
      await js.runTopLevel(
        statement,
        onValue: (s, value) =>
            s is JsExpressionStatement &&
                s.expression is! JsAssign &&
                !_printsItself(s.expression)
            ? shell.showValue(value)
            : null,
      );
    } on JsCancelled {
      shell.flush();
      rethrow;
    } catch (error) {
      shell.flush();
      throw MongoScriptError(
        shell.statement,
        _describe(error, script),
        shell.database,
      );
    }
    shell.flush();
  }
  return shell.database;
}

/// Calls whose value isn't worth showing: `print(…)`, `use(…)`…
bool _printsItself(JsExpr e) => switch (e) {
  JsCall(callee: JsIdentifier(:final name)) => const {
    'print',
    'printjson',
    'use',
    'show',
    'sleep',
  }.contains(name),
  JsCall(callee: JsMember(object: JsIdentifier(name: 'console'))) => true,
  JsCall(callee: JsMember(property: 'forEach')) => true,
  _ => false,
};

Object _describe(Object error, String script) => switch (error) {
  final JsThrow e
      when e.value is Map && (e.value! as Map)['driverError'] != null =>
    _withPosition(
      (e.value! as Map)['driverError'] as DriverException,
      e,
      script,
    ),
  final JsThrow e => jsErrorMessage(e, script),
  final DriverException e => e,
  final FormatException e => e.message,
  _ => '$error',
};

DriverException _withPosition(DriverException e, JsThrow at, String script) =>
    at.offset == null
    ? e
    : DriverException(
        '${e.message} (${jsPosition(script, at.offset!)})',
        code: e.code,
        detail: e.detail,
        hint: e.hint,
      );

/// The shell state of one run: the current database and what was shown.
class _Shell {
  _Shell(this.driver, this.database, this.limit, this.maxDocuments, this.emit);

  final DocumentDriver driver;
  String database;
  final int limit;
  final int maxDocuments;
  final void Function(String statement, MongoShellResult result) emit;

  late final JsInterpreter js;

  /// Source of the top-level statement running.
  String statement = '';
  final _watch = Stopwatch();

  /// Printed lines not yet emitted.
  final _printed = <String>[];
  static const _maxPrinted = 2000;

  void startStatement(String text) {
    statement = text;
    _watch
      ..reset()
      ..start();
  }

  Future<MongoShellResult> run(
    String db,
    MongoStatement s, {
    bool all = false,
  }) async {
    final result = await runParsedMongoStatement(
      driver,
      db,
      s,
      limit: limit,
      maxDocuments: maxDocuments,
      all: all,
    );
    toJs(result.page.documents);
    return result;
  }

  void install(JsInterpreter js) {
    this.js = js;
    js
      ..hostErrorToJs = _errorToJs
      ..define('db', _Db(this, database));
    final print = _fn('print', (_, _, a) {
      _print(a.map((v) => v is String ? v : _inspect(v)).join(' '));
      return jsUndefined;
    });
    js
      ..define('print', print)
      ..define('console', <String, Object?>{
        for (final name in const ['log', 'info', 'warn', 'error', 'debug'])
          name: print,
      })
      ..define(
        'printjson',
        _fn('printjson', (_, _, a) async {
          final value = a.isEmpty ? jsUndefined : a.first;
          await showValue(value, printed: true);
          return jsUndefined;
        }),
      )
      ..define('tojson', _fn('tojson', (_, _, a) => _inspect(a.firstOrNull)))
      ..define(
        'use',
        _fn('use', (_, _, a) {
          final name = jsToString(a.firstOrNull ?? '').trim();
          if (name.isEmpty) throw jsTypeError('use(…) needs a database name');
          database = name;
          js.assignVariable(js.globals, 'db', _Db(this, name));
          _print('switched to db $name');
          return jsUndefined;
        }),
      )
      ..define(
        'show',
        _fn('show', (_, _, a) async {
          final result = await run(
            database,
            MongoShow(jsToString(a.firstOrNull ?? '')),
          );
          _emit(result);
          return jsUndefined;
        }),
      )
      ..define(
        'sleep',
        _fn('sleep', (_, _, a) async {
          var left = jsToNumber(a.firstOrNull ?? 0).toInt();
          // In steps, so cancel stops it.
          while (left > 0 && !js.cancelled) {
            final step = left.clamp(0, 200);
            await Future<void>.delayed(Duration(milliseconds: step));
            left -= step;
          }
          return jsUndefined;
        }),
      );
    _installBson(js);
  }

  /// Server errors become catchable `MongoServerError`s.
  Object? _errorToJs(Object error) => switch (error) {
    DriverException(:final message, :final code) => jsErrorObject(
      'MongoServerError',
      message,
      {'codeName': ?code, 'driverError': error},
    ),
    FormatException(:final message) => jsErrorObject(
      'MongoshInvalidInputError',
      message,
    ),
    _ => null,
  };

  void _print(String line) {
    _printed.add(line);
    if (_printed.length >= _maxPrinted) flush();
  }

  /// Emits printed lines.
  void flush() {
    if (_printed.isEmpty) return;
    final text = _printed.join('\n');
    _printed.clear();
    emit(
      statement,
      MongoShellResult(
        page: DocumentPage(
          documents: const [],
          elapsed: _watch.elapsed,
          hasMore: false,
        ),
        summary: 'Output',
        text: text,
      ),
    );
  }

  void _emit(MongoShellResult result) {
    flush();
    emit(statement, result);
  }

  /// Shows [value]: documents in the grid, anything else as text. A cursor
  /// shows its first page.
  Future<void> showValue(Object? value, {bool printed = false}) async {
    if (identical(value, jsUndefined) && !printed) return;
    if (value is _Cursor) {
      _emit(await value.page());
      return;
    }
    Object? bson;
    try {
      bson = toBson(value);
    } on JsThrow {
      // A shell object (db, a collection): show its name.
      _print(_inspect(value));
      return;
    }
    final documents = switch (bson) {
      final Map<String, dynamic> doc => [doc],
      final List<Object?> list when list.every((v) => v is Map) => [
        for (final v in list) v! as Map<String, dynamic>,
      ],
      final List<Object?> list => [
        for (final v in list) <String, dynamic>{'value': v},
      ],
      _ => null,
    };
    if (documents == null) {
      _print(_inspect(value));
      return;
    }
    _emit(
      MongoShellResult(
        page: DocumentPage(
          documents: documents,
          elapsed: _watch.elapsed,
          hasMore: false,
        ),
        summary: '${documents.length} document(s)',
      ),
    );
  }

  String _inspect(Object? value) {
    try {
      return formatMongo(toBson(value));
    } on JsThrow {
      return jsInspect(value);
    }
  }
}

JsNativeFunction _fn(String name, JsNativeImpl impl) =>
    JsNativeFunction(name, impl);

Object? _arg(List<Object?> args, int i) =>
    i < args.length ? args[i] : jsUndefined;

/// Script arguments as BSON, without trailing undefined ones.
List<Object?> _bsonArgs(List<Object?> args) {
  var n = args.length;
  while (n > 0 && identical(args[n - 1], jsUndefined)) {
    n--;
  }
  return [for (final a in args.take(n)) toBson(a)];
}

/// A database: `db`, or what `db.getSiblingDB(name)` returns. Other
/// properties are collections.
class _Db extends JsHostObject {
  _Db(this.shell, this.name);

  final _Shell shell;
  final String name;

  Future<MongoShellResult> _call(String method, List<Object?> args) =>
      shell.run(name, MongoDbCall(method, _bsonArgs(args)));

  late final _methods = <String, JsNativeFunction>{
    'getName': _fn('getName', (_, _, _) => name),
    'toString': _fn('toString', (_, _, _) => name),
    'getSiblingDB': _fn('getSiblingDB', (_, _, a) {
      final other = _arg(a, 0);
      if (other is! String || other.isEmpty) {
        throw jsTypeError('getSiblingDB(…) needs a database name');
      }
      return _Db(shell, other);
    }),
    'getCollection': _fn('getCollection', (_, _, a) {
      final collection = _arg(a, 0);
      if (collection is! String || collection.isEmpty) {
        throw jsTypeError('getCollection(…) needs a collection name');
      }
      return _Collection(this, collection);
    }),
    'getCollectionNames': _fn('getCollectionNames', (_, _, a) async {
      final result = await _call('getCollectionNames', const []);
      return <Object?>[for (final d in result.page.documents) d['name']]
        ..sort((x, y) => '$x'.compareTo('$y'));
    }),
    'getCollectionInfos': _fn('getCollectionInfos', (_, _, a) async {
      final filter = toBson(_arg(a, 0));
      final result = await shell.run(
        name,
        MongoDbCall('runCommand', [
          {'listCollections': 1, if (filter is Map) 'filter': filter},
        ]),
      );
      final cursor = result.page.documents.firstOrNull?['cursor'];
      return toJs(<Object?>[
        if (cursor is Map && cursor['firstBatch'] is List)
          ...cursor['firstBatch'] as List,
      ]);
    }),
    'runCommand': _first('runCommand'),
    'adminCommand': _first('adminCommand'),
    'stats': _first('stats'),
    'serverStatus': _fn(
      'serverStatus',
      (_, _, _) async => (await _call('runCommand', [
        {'serverStatus': 1},
      ])).page.documents.first,
    ),
    'version': _fn('version', (_, _, _) async {
      final result = await _call('adminCommand', [
        {'buildInfo': 1},
      ]);
      return result.page.documents.first['version'];
    }),
    'createCollection': _fn('createCollection', (_, _, a) async {
      await _call('createCollection', a);
      return <String, Object?>{'ok': 1};
    }),
    'dropDatabase': _fn('dropDatabase', (_, _, _) async {
      await _call('dropDatabase', const []);
      return <String, Object?>{'ok': 1, 'dropped': name};
    }),
  };

  /// A method whose result is the reply document.
  JsNativeFunction _first(String method) => _fn(
    method,
    (_, _, a) async => (await _call(method, a)).page.documents.firstOrNull,
  );

  @override
  Object? getProperty(JsInterpreter js, String property) =>
      _methods[property] ?? _Collection(this, property);

  @override
  String toString() => name;
}

/// A collection; other properties are sub-collections (`db.a.b`).
class _Collection extends JsHostObject {
  _Collection(this.db, this.name);

  final _Db db;
  final String name;

  _Shell get shell => db.shell;

  Future<MongoShellResult> _call(String method, List<Object?> args) =>
      shell.run(db.name, MongoCollectionCall(name, method, _bsonArgs(args)));

  static const _cursorMethods = {'find', 'aggregate'};

  /// Methods returning the reply's first document.
  static const _documentMethods = {
    'insertOne', 'insert', 'insertMany', 'updateOne', 'updateMany', //
    'replaceOne', 'deleteOne', 'deleteMany', 'remove', 'dropIndex', 'stats', //
    'findOne', 'findOneAndUpdate', 'findOneAndReplace', 'findOneAndDelete', //
  };

  static const _countMethods = {
    'countDocuments',
    'estimatedDocumentCount',
    'count',
  };

  @override
  Object? getProperty(JsInterpreter js, String property) {
    if (_cursorMethods.contains(property)) {
      return _fn(property, (_, _, a) => _Cursor(this, property, _bsonArgs(a)));
    }
    if (_documentMethods.contains(property)) {
      return _fn(property, (_, _, a) async {
        final docs = (await _call(property, a)).page.documents;
        return docs.firstOrNull;
      });
    }
    if (_countMethods.contains(property)) {
      return _fn(property, (_, _, a) async {
        final docs = (await _call(property, a)).page.documents;
        return docs.firstOrNull?['count'] ?? 0;
      });
    }
    return switch (property) {
      'getName' => _fn(property, (_, _, _) => name),
      'getFullName' => _fn(property, (_, _, _) => '${db.name}.$name'),
      'toString' => _fn(property, (_, _, _) => '${db.name}.$name'),
      'getDB' => _fn(property, (_, _, _) => db),
      'distinct' => _fn(property, (_, _, a) async {
        final field = _arg(a, 0);
        final docs = (await _call(property, a)).page.documents;
        return <Object?>[for (final d in docs) d['$field']];
      }),
      'getIndexes' || 'getIndices' => _fn(property, (_, _, a) async {
        return <Object?>[...(await _call('getIndexes', a)).page.documents];
      }),
      'createIndex' => _fn(property, (_, _, a) async {
        final result = await _call(property, a);
        // mongosh returns the index name.
        return result.summary.replaceFirst(
          RegExp(r'^Index (.*) created$'),
          r'$1',
        );
      }),
      'drop' => _fn(property, (_, _, a) async {
        await _call(property, a);
        return true;
      }),
      _ => _Collection(db, '$name.$property'),
    };
  }

  @override
  String toString() => '${db.name}.$name';
}

/// `find(…)` / `aggregate(…)`: options are chained until the documents are
/// read (`toArray`, `forEach`, `next`…) or the cursor is shown.
class _Cursor extends JsHostObject {
  _Cursor(this.collection, this.method, this.args);

  final _Collection collection;
  final String method;
  final List<Object?> args;
  final _chain = <(String, List<Object?>)>[];
  final _maps = <Object>[];

  List<Object?>? _docs;
  int _position = 0;

  bool get _aggregate => method == 'aggregate';

  _Shell get shell => collection.shell;

  MongoCollectionCall _statement([
    List<(String, List<Object?>)> extra = const [],
  ]) {
    if (!_aggregate) {
      return MongoCollectionCall(collection.name, method, args, [
        ..._chain,
        ...extra,
      ]);
    }
    // Cursor options of an aggregation go in its options document.
    final options = <String, dynamic>{
      if (args.length > 1 && args[1] is Map)
        ...(args[1]! as Map).cast<String, dynamic>(),
      for (final (name, a) in _chain) name: a.isEmpty ? true : a.first,
    };
    return MongoCollectionCall(collection.name, method, [
      args.isEmpty ? <Object?>[] : args.first,
      options,
    ], extra);
  }

  /// The first page, to show the cursor.
  Future<MongoShellResult> page() async {
    if (_maps.isEmpty) {
      return shell.run(collection.db.name, _statement());
    }
    final docs = await _all();
    final shown = docs.take(shell.limit).toList();
    final bson = toBson(shown)! as List<Object?>;
    return MongoShellResult(
      page: DocumentPage(
        documents: [
          for (final d in bson)
            d is Map<String, dynamic> ? d : <String, dynamic>{'value': d},
        ],
        elapsed: Duration.zero,
        hasMore: docs.length > shown.length,
      ),
      summary:
          '${shown.length}${docs.length > shown.length ? '+' : ''} '
          'document(s)',
    );
  }

  Future<List<Object?>> _all() async {
    if (_docs case final docs?) return docs;
    final result = await shell.run(collection.db.name, _statement(), all: true);
    var docs = <Object?>[...result.page.documents];
    for (final map in _maps) {
      final mapped = <Object?>[];
      for (final d in docs) {
        mapped.add(await shell.js.call(map, jsUndefined, [d]));
      }
      docs = mapped;
    }
    return _docs = docs;
  }

  static const _findOptions = {
    'sort', 'limit', 'skip', 'projection', 'project', 'hint', 'collation', //
    'maxTimeMS', 'comment', 'batchSize', 'pretty', 'allowDiskUse', //
    'noCursorTimeout', 'readPref', 'readConcern', //
  };

  @override
  FutureOr<Object?> getProperty(JsInterpreter js, String property) {
    if (_findOptions.contains(property)) {
      return _fn(property, (_, _, a) {
        if (_docs != null) {
          throw jsError(
            'MongoCursorExhaustedError',
            'Cursor already read; .$property(…) must come before it',
          );
        }
        if (_aggregate) {
          if (const {
            'allowDiskUse',
            'maxTimeMS',
            'comment',
            'hint',
            'collation',
            'batchSize',
          }.contains(property)) {
            _chain.add((property, _bsonArgs(a)));
          }
        } else if (!const {
          'pretty',
          'allowDiskUse',
          'noCursorTimeout',
          'readPref',
          'readConcern',
        }.contains(property)) {
          _chain.add((property, _bsonArgs(a)));
        }
        return this;
      });
    }
    return switch (property) {
      'toArray' => _fn(property, (_, _, _) async => <Object?>[...await _all()]),
      'forEach' => _fn(property, (js, _, a) async {
        final fn = _arg(a, 0);
        for (final d in await _all()) {
          final r = await js.call(fn, jsUndefined, [d]);
          if (r == false) break;
        }
        return jsUndefined;
      }),
      'map' => _fn(property, (_, _, a) {
        final fn = _arg(a, 0);
        if (fn is! JsCallable) throw jsTypeError('map(…) needs a function');
        _maps.add(fn);
        return this;
      }),
      'hasNext' => _fn(
        property,
        (_, _, _) async => _position < (await _all()).length,
      ),
      'next' || 'tryNext' => _fn(property, (_, _, _) async {
        final docs = await _all();
        return _position < docs.length ? docs[_position++] : null;
      }),
      'isExhausted' => _fn(
        property,
        (_, _, _) => _docs != null && _position >= _docs!.length,
      ),
      'close' => _fn(property, (_, _, _) => jsUndefined),
      'itcount' => _fn(
        property,
        (_, _, _) async => (await _all()).length - _position,
      ),
      'count' || 'size' => _fn(property, (_, _, _) async {
        if (_aggregate) return (await _all()).length;
        final result = await shell.run(
          collection.db.name,
          _statement([('count', const [])]),
        );
        return result.page.documents.firstOrNull?['count'] ?? 0;
      }),
      'explain' => _fn(property, (_, _, _) async {
        final result = await shell.run(
          collection.db.name,
          _statement([('explain', const [])]),
        );
        return result.page.documents.firstOrNull;
      }),
      _ => jsUndefined,
    };
  }

  @override
  Future<List<Object?>>? iterate(JsInterpreter js) => _all();

  @override
  String toString() => '${collection.db.name}.${collection.name}.$method(…)';
}

/// `ObjectId`, `ISODate`, `NumberLong`… as functions (with or without
/// `new`).
void _installBson(JsInterpreter js) {
  JsNativeFunction type(
    String name,
    Object? Function(List<Object?> a) make, {
    bool Function(Object? v)? isInstance,
    Map<String, Object?> properties = const {},
  }) {
    Object? impl(JsInterpreter _, Object? _, List<Object?> a) {
      try {
        return make(a);
      } on JsThrow {
        rethrow;
      } catch (e) {
        throw jsTypeError(
          'Invalid $name(…): ${e is FormatException ? e.message : e}',
        );
      }
    }

    return JsNativeFunction(
      name,
      impl,
      hasInstance: isInstance,
      properties: properties,
    );
  }

  String text(List<Object?> a, String name) {
    final v = _arg(a, 0);
    if (v is String) return v;
    if (v is num || v is Int64 || v is Decimal) return jsToString(v);
    throw jsTypeError('$name(…) needs a value');
  }

  final objectId = type(
    'ObjectId',
    (a) => a.isEmpty || identical(a.first, jsUndefined)
        ? ObjectId()
        : a.first is ObjectId
        ? a.first
        : ObjectId.fromHexString(text(a, 'ObjectId')),
    isInstance: (v) => v is ObjectId,
    properties: {
      'isValid': _fn(
        'isValid',
        (_, _, a) =>
            _arg(a, 0) is ObjectId ||
            _arg(a, 0) is String &&
                ObjectId.isValidHexId(_arg(a, 0)! as String),
      ),
    },
  );
  final isoDate = type('ISODate', (a) {
    if (a.isEmpty) return JsDate(DateTime.now().millisecondsSinceEpoch);
    final v = a.first;
    final time = v is String
        ? parseJsDate(v, utcByDefault: true)
        : jsDateTime(a);
    if (!time.isFinite) {
      throw jsTypeError('Invalid ISODate("${jsToString(v)}")');
    }
    return JsDate(time);
  }, isInstance: (v) => v is JsDate);
  final long = type('Long', (a) {
    final v = _arg(a, 0);
    if (v is Int64) return v;
    if (v is num) return Int64(v.toInt());
    return Int64.parseInt(text(a, 'Long'));
  }, isInstance: (v) => v is Int64);
  final int32 = type('Int32', (a) {
    final v = _arg(a, 0);
    final n = v is String ? int.parse(v) : jsToNumber(v).toInt();
    return n.toSigned(32);
  });
  final decimal = type(
    'Decimal128',
    (a) => Decimal.parse(text(a, 'Decimal128')),
    isInstance: (v) => v is Decimal,
  );
  js
    ..define('ObjectId', objectId)
    ..define('ObjectID', objectId)
    ..define('ISODate', isoDate)
    ..define('Long', long)
    ..define('NumberLong', long)
    ..define('Int32', int32)
    ..define('NumberInt', int32)
    ..define('Decimal128', decimal)
    ..define('NumberDecimal', decimal)
    ..define('Double', type('Double', (a) => jsToNumber(_arg(a, 0)).toDouble()))
    ..define(
      'UUID',
      type(
        'UUID',
        (a) => a.isEmpty
            ? UuidValue.fromString(const Uuid().v4())
            : UuidValue.withValidation(text(a, 'UUID')),
        isInstance: (v) => v is UuidValue,
      ),
    )
    ..define(
      'Timestamp',
      type('Timestamp', (a) {
        final first = _arg(a, 0);
        if (first is Map) {
          return Timestamp(
            jsToNumber(first['t']).toInt(),
            jsToNumber(first['i']).toInt(),
          );
        }
        return Timestamp(
          jsToNumber(_arg(a, 0)).toInt(),
          jsToNumber(_arg(a, 1)).toInt(),
        );
      }),
    )
    ..define(
      'BinData',
      type(
        'BinData',
        (a) => BsonBinary.from(
          base64Decode(jsToString(_arg(a, 1))),
          subType: jsToNumber(_arg(a, 0)).toInt(),
        ),
      ),
    )
    ..define('Code', type('Code', (a) => JsCode(jsToString(_arg(a, 0)))));
}
