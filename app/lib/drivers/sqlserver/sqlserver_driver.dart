import 'dart:async';
import 'dart:io';

import 'package:mssql/mssql.dart';

import '../driver.dart';
import '../serial_queue.dart';
import '../sql_dialect.dart';

/// Microsoft SQL Server and Azure SQL via the pure-Dart mssql package
/// (TDS 7.4). Schemas are those of the connection's database.
///
/// Like the other drivers it keeps two connections: one for statements and
/// one for metadata, so browsing works while a query runs. A connection
/// takes one request at a time, so metadata requests queue. TDS has no
/// separate cancel here, so stopping a statement (Cancel, or a result over
/// the row limit) closes the statement connection; the next statement opens
/// a new one.
class SqlServerDriver implements SqlDriver {
  SqlServerDriver(this.config);

  @override
  final ConnectionConfig config;

  @override
  Set<SqlFeature> get features => const {
    SqlFeature.constraints,
    SqlFeature.foreignKeys,
    SqlFeature.indexes,
    SqlFeature.triggers,
    SqlFeature.routines,
    SqlFeature.sequences,
    SqlFeature.rowEditing,
    SqlFeature.transactions,
    SqlFeature.sessions,
    SqlFeature.locks,
  };

  @override
  SqlDialect get dialect => const SqlServerDialect();

  static const _timeout = Duration(seconds: 15);

  String? _password;
  MssqlConnection? _query;
  MssqlConnection? _meta;
  int? _querySpid;
  int? _metaSpid;
  final _metaQueue = SerialQueue();
  final _queryQueue = SerialQueue();
  bool _running = false;
  bool _cancelled = false;

  Future<MssqlConnection> _open() => MssqlConnection.connect(
    host: config.host,
    port: config.port,
    user: config.username,
    password: _password ?? '',
    database: config.database,
    applicationName: 'DB Client',
    encryptMode: config.tlsMode == TlsMode.disable
        ? MssqlEncryptMode.disabled
        : MssqlEncryptMode.mandatory,
    trustServerCertificate: config.tlsMode == TlsMode.require,
    timeout: _timeout,
  );

  static Future<int?> _spid(MssqlConnection connection) async {
    final result = await connection.query('SELECT @@SPID');
    return _int(result.rows.firstOrNull?.valueAt(0));
  }

  MssqlConnection get _metaConn {
    final meta = _meta;
    if (meta == null || !meta.isOpen) {
      throw const DriverException('Not connected');
    }
    return meta;
  }

  /// The statement connection, reopened after a cancel or a stopped
  /// result.
  Future<MssqlConnection> _queryConn() async {
    final query = _query;
    if (query != null && query.isOpen) return query;
    if (_meta == null) throw const DriverException('Not connected');
    final opened = await _open();
    _query = opened;
    _querySpid = await _spid(opened);
    return opened;
  }

  @override
  Future<void> connect(String? password) => _guard(() async {
    _password = password;
    _meta = await _open();
    _metaSpid = await _spid(_meta!);
    await _queryConn();
  });

  @override
  Future<void> close() async {
    for (final connection in [_query, _meta]) {
      try {
        await connection?.close();
      } catch (_) {
        // Already closed.
      }
    }
    _query = null;
    _meta = null;
  }

  @override
  Future<Duration> ping() => _guard(() async {
    final watch = Stopwatch()..start();
    await _select('SELECT 1');
    return watch.elapsed;
  });

  @override
  Future<void> cancel() async {
    if (!_running) return;
    _cancelled = true;
    final query = _query;
    _query = null;
    try {
      await query?.close();
    } catch (_) {
      // Closing is the cancel.
    }
  }

  /// Closes the statement connection to stop a result that is no longer
  /// read; the next statement opens a new one.
  Future<void> _abandonQuery() async {
    final query = _query;
    _query = null;
    try {
      await query?.close();
    } catch (_) {
      // Already broken by the abandoned stream.
    }
  }

  @override
  Future<QueryResult> execute(String sql, {int maxRows = 10000}) =>
      _queryQueue.run(
        () => _statement(() async {
          final watch = Stopwatch()..start();
          final connection = await _queryConn();
          if (!isRowQuery(sql)) {
            final result = await connection.query(sql);
            final rows = <List<Object?>>[];
            final budget = RowBudget(maxRows: maxRows);
            for (final row in result.rows) {
              if (budget.full) break;
              rows.add(row.values);
              budget.add(row.values);
            }
            return QueryResult(
              columns: [
                for (final c in result.columns)
                  ResultColumn(
                    name: c.name,
                    dataType: _typeOf(c.typeInfo.typeId, c.typeInfo.size),
                  ),
              ],
              rows: rows,
              affectedRows: result.columns.isEmpty ? result.rowsAffected : 0,
              elapsed: watch.elapsed,
              truncated: rows.length < result.rows.length,
            );
          }

          final described = _describe(sql);
          final rows = <List<Object?>>[];
          final budget = RowBudget(maxRows: maxRows);
          List<String>? names;
          var truncated = false;
          await for (final row in connection.queryStream(sql)) {
            names ??= row.columnNames;
            if (budget.full) {
              truncated = true;
              break;
            }
            rows.add(row.values);
            budget.add(row.values);
          }
          if (truncated) await _abandonQuery();
          return QueryResult(
            columns: _columns(names, await described),
            rows: rows,
            affectedRows: 0,
            elapsed: watch.elapsed,
            truncated: truncated,
          );
        }),
      );

  /// Rows are read as [onRow] takes them, so a slow consumer holds the
  /// network back instead of buffering.
  @override
  Future<int> executeStream(
    String sql, {
    required void Function(List<ResultColumn> columns) onColumns,
    required FutureOr<void> Function(List<Object?> row) onRow,
  }) => _queryQueue.run(
    () => _statement(() async {
      final connection = await _queryConn();
      final described = await _describe(sql);
      var count = 0;
      var started = false;
      var completed = false;
      try {
        await for (final row in connection.queryStream(sql)) {
          if (!started) {
            started = true;
            onColumns(_columns(row.columnNames, described));
          }
          await onRow(row.values);
          count++;
        }
        completed = true;
      } finally {
        if (!completed) await _abandonQuery();
      }
      if (!started) onColumns(_columns(null, described));
      return count;
    }),
  );

  /// Result columns with their declared types (`nvarchar(50)`), which rows
  /// don't carry; null when the server can't describe [sql].
  Future<List<(String, String)>?> _describe(String sql) async {
    try {
      final rows = await _select(
        'SELECT name, system_type_name '
        'FROM sys.dm_exec_describe_first_result_set(@sql, NULL, 0) '
        'WHERE is_hidden = 0 ORDER BY column_ordinal',
        {'sql': sql},
      );
      return [for (final r in rows) (r[0] ?? '', r[1] ?? '')];
    } on DriverException {
      return null;
    }
  }

  static List<ResultColumn> _columns(
    List<String>? names,
    List<(String, String)>? described,
  ) {
    if (names == null) {
      return [
        for (final (name, type) in described ?? const <(String, String)>[])
          ResultColumn(name: name, dataType: type),
      ];
    }
    return [
      for (final (i, name) in names.indexed)
        ResultColumn(
          name: name,
          dataType: described != null && i < described.length
              ? described[i].$2
              : '',
        ),
    ];
  }

  /// Runs a statement on the query connection, turning a cancel into an
  /// error the editor shows as such.
  Future<T> _statement<T>(Future<T> Function() body) => _guard(() async {
    _running = true;
    _cancelled = false;
    try {
      return await body();
    } catch (e) {
      if (_cancelled) {
        throw const DriverException('Canceling statement due to user request');
      }
      rethrow;
    } finally {
      _running = false;
    }
  });

  /// Type of a result column from its TDS type id and size.
  static String _typeOf(int id, int size) {
    return switch (id) {
      0x30 => 'tinyint',
      0x32 || 0x68 => 'bit',
      0x34 => 'smallint',
      0x38 => 'int',
      0x7F => 'bigint',
      0x26 => switch (size) {
        1 => 'tinyint',
        2 => 'smallint',
        4 => 'int',
        _ => 'bigint',
      },
      0x3B => 'real',
      0x3E => 'float',
      0x6D => size == 4 ? 'real' : 'float',
      0x3C || 0x7A || 0x6E => 'money',
      0x3A => 'smalldatetime',
      0x3D || 0x6F => 'datetime',
      0x28 => 'date',
      0x29 => 'time',
      0x2A => 'datetime2',
      0x2B => 'datetimeoffset',
      0x6A || 0x6C => 'decimal',
      0x24 => 'uniqueidentifier',
      0xA7 => 'varchar',
      0xAF => 'char',
      0xE7 => 'nvarchar',
      0xEF => 'nchar',
      0xA5 => 'varbinary',
      0xAD => 'binary',
      0x23 => 'text',
      0x63 => 'ntext',
      0x22 => 'image',
      0xF1 => 'xml',
      0x62 => 'sql_variant',
      _ => 'type $id',
    };
  }

  // Sessions ----------------------------------------------------------------

  @override
  Future<List<SessionInfo>> listSessions() async {
    final rows = await _select(
      'SELECT s.session_id, s.login_name, COALESCE(s.host_name, \'\'), '
      'COALESCE(DB_NAME(s.database_id), \'\'), COALESCE(s.program_name, \'\'), '
      'COALESCE(r.status, s.status), COALESCE(r.wait_type, \'\'), '
      "COALESCE(t.text, ''), "
      'DATEDIFF(SECOND, COALESCE(r.start_time, s.last_request_start_time), '
      'GETDATE()), COALESCE(r.blocking_session_id, 0) '
      'FROM sys.dm_exec_sessions s '
      'LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id '
      'OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t '
      'WHERE s.is_user_process = 1 '
      "ORDER BY CASE WHEN COALESCE(r.status, s.status) = 'sleeping' "
      'THEN 1 ELSE 0 END, s.session_id',
    );
    final own = {'$_querySpid', '$_metaSpid'};
    return [
      for (final row in rows)
        SessionInfo(
          id: row[0]!,
          user: row[1] ?? '',
          client: row[2]!,
          database: row[3]!,
          application: row[4]!,
          state: switch (row[5]) {
            'sleeping' => 'idle',
            'running' || 'runnable' => 'active',
            final s => s ?? '',
          },
          waitingOn: row[6]!,
          query: row[7]!,
          duration: Duration(seconds: int.tryParse(row[8] ?? '') ?? 0),
          blockedBy: [if (row[9] != null && row[9] != '0') row[9]!],
          own: own.contains(row[0]),
        ),
    ];
  }

  @override
  Future<List<LockInfo>> listLocks() async => [
    for (final row in await _select(
      'SELECT request_session_id, resource_type, request_mode, '
      "CASE WHEN request_status = 'GRANT' THEN 1 ELSE 0 END, "
      "CASE WHEN resource_type = 'OBJECT' THEN "
      'COALESCE(OBJECT_SCHEMA_NAME(resource_associated_entity_id, '
      "resource_database_id) + '.' + OBJECT_NAME("
      'resource_associated_entity_id, resource_database_id), \'\') '
      "ELSE RTRIM(resource_description) END "
      'FROM sys.dm_tran_locks '
      "WHERE resource_type <> 'DATABASE' AND request_session_id <> @@SPID",
    ))
      LockInfo(
        sessionId: row[0] ?? '',
        type: row[1] ?? '',
        mode: row[2] ?? '',
        granted: row[3] == '1',
        target: row[4] ?? '',
      ),
  ];

  @override
  Future<void> killSession(String id, {bool queryOnly = false}) async {
    if (queryOnly) {
      throw const DriverException(
        'SQL Server can only end a whole session (KILL), not just its '
        'running statement',
      );
    }
    await _select('KILL ${int.parse(id)}');
  }

  /// One transaction; SQL Server's DDL is transactional too.
  @override
  Future<void> executeAll(List<String> statements) => _queryQueue.run(
    () => _guard(() async {
      final connection = await _queryConn();
      await connection.execute('BEGIN TRANSACTION');
      try {
        for (final sql in statements) {
          await connection.execute(sql);
        }
        await connection.execute('COMMIT TRANSACTION');
      } catch (_) {
        try {
          await connection.execute('IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION');
        } catch (_) {
          // Keep the original error.
        }
        rethrow;
      }
    }),
  );

  // Metadata ----------------------------------------------------------------

  /// Runs a metadata query; values as text, nulls kept.
  Future<List<List<String?>>> _select(
    String sql, [
    Map<String, Object?> params = const {},
  ]) => _metaQueue.run(
    () => _guard(() async {
      final result = await _metaConn.query(sql, params);
      return [
        for (final row in result.rows)
          [for (final v in row.values) v == null ? null : _text(v)],
      ];
    }),
  );

  static String _text(Object value) => switch (value) {
    bool() => value ? '1' : '0',
    _ => '$value',
  };

  static int? _int(Object? value) => switch (value) {
    int() => value,
    _ => int.tryParse('$value'),
  };

  String _object(String schema, String object) =>
      dialect.qualifiedName(schema, object);

  @override
  Future<List<String>> listSchemas() async => [
    for (final row in await _select(
      'SELECT name FROM sys.schemas WHERE schema_id < 16384 '
      "AND name NOT IN ('guest', 'INFORMATION_SCHEMA', 'sys') ORDER BY name",
    ))
      row[0]!,
  ];

  @override
  Future<List<DbObject>> listObjects(String schema) async => [
    for (final row in await _select(
      'SELECT o.name, o.type FROM sys.objects o '
      'JOIN sys.schemas s ON s.schema_id = o.schema_id '
      "WHERE s.name = @s AND o.type IN ('U', 'V', 'SO') "
      'AND o.is_ms_shipped = 0 ORDER BY o.name',
      {'s': schema},
    ))
      DbObject(
        schema: schema,
        name: row[0]!,
        kind: switch (row[1]?.trim()) {
          'V' => DbObjectKind.view,
          'SO' => DbObjectKind.sequence,
          _ => DbObjectKind.table,
        },
      ),
  ];

  /// `nvarchar(50)`, `decimal(10,2)`, `varchar(max)`… from sys.columns.
  static String _declaredType(
    String type,
    int maxLength,
    int precision,
    int scale,
  ) {
    switch (type) {
      case 'varchar' || 'char' || 'varbinary' || 'binary':
        return '$type(${maxLength == -1 ? 'max' : maxLength})';
      case 'nvarchar' || 'nchar':
        return '$type(${maxLength == -1 ? 'max' : maxLength ~/ 2})';
      case 'decimal' || 'numeric':
        return '$type($precision,$scale)';
      case 'datetime2' || 'datetimeoffset' || 'time':
        return scale == 7 ? type : '$type($scale)';
      default:
        return type;
    }
  }

  @override
  Future<List<ColumnInfo>> listColumns(String schema, String object) async => [
    for (final row in await _select(
      'SELECT c.name, TYPE_NAME(c.user_type_id), c.max_length, c.precision, '
      'c.scale, c.is_nullable, OBJECT_DEFINITION(c.default_object_id), '
      'c.is_identity, cc.definition, '
      'CASE WHEN EXISTS (SELECT 1 FROM sys.index_columns ic '
      '  JOIN sys.indexes i ON i.object_id = ic.object_id '
      '  AND i.index_id = ic.index_id '
      '  WHERE i.is_primary_key = 1 AND ic.object_id = c.object_id '
      '  AND ic.column_id = c.column_id) THEN 1 ELSE 0 END, '
      'CAST(ep.value AS nvarchar(max)) '
      'FROM sys.columns c '
      'LEFT JOIN sys.computed_columns cc '
      '  ON cc.object_id = c.object_id AND cc.column_id = c.column_id '
      'LEFT JOIN sys.extended_properties ep ON ep.major_id = c.object_id '
      "  AND ep.minor_id = c.column_id AND ep.class = 1 "
      "  AND ep.name = 'MS_Description' "
      'WHERE c.object_id = OBJECT_ID(@o) ORDER BY c.column_id',
      {'o': _object(schema, object)},
    ))
      ColumnInfo(
        name: row[0]!,
        dataType: _declaredType(
          row[1] ?? '',
          int.tryParse(row[2] ?? '') ?? 0,
          int.tryParse(row[3] ?? '') ?? 0,
          int.tryParse(row[4] ?? '') ?? 0,
        ),
        nullable: row[5] == '1',
        defaultValue: [
          if (row[8] case final computed?) 'AS $computed',
          ?row[6],
          if (row[7] == '1') 'IDENTITY',
        ].join(' ').nullIfEmpty,
        isPrimaryKey: row[9] == '1',
        comment: row[10],
      ),
  ];

  @override
  Future<List<IndexInfo>> listIndexes(String schema, String object) async {
    final table = _object(schema, object);
    final rows = await _select(
      'SELECT i.name, i.is_unique, i.is_primary_key, i.type_desc, '
      'COL_NAME(ic.object_id, ic.column_id), ic.is_descending_key, '
      'ic.is_included_column, i.filter_definition, i.is_unique_constraint '
      'FROM sys.indexes i JOIN sys.index_columns ic '
      '  ON ic.object_id = i.object_id AND ic.index_id = i.index_id '
      'WHERE i.object_id = OBJECT_ID(@o) AND i.name IS NOT NULL '
      'ORDER BY i.name, ic.is_included_column, ic.key_ordinal, '
      'ic.index_column_id',
      {'o': table},
    );
    final byName = <String, List<List<String?>>>{};
    for (final row in rows) {
      byName.putIfAbsent(row[0]!, () => []).add(row);
    }
    return [
      for (final MapEntry(key: name, value: parts) in byName.entries)
        _index(table, name, parts),
    ];
  }

  IndexInfo _index(String table, String name, List<List<String?>> parts) {
    final first = parts.first;
    final keys = [
      for (final p in parts)
        if (p[6] != '1')
          '${dialect.quoteIdent(p[4]!)}${p[5] == '1' ? ' DESC' : ''}',
    ].join(', ');
    final included = [
      for (final p in parts)
        if (p[6] == '1') dialect.quoteIdent(p[4]!),
    ].join(', ');
    final clustered = first[3] == 'CLUSTERED' ? 'CLUSTERED' : 'NONCLUSTERED';
    final primary = first[2] == '1';
    final String definition;
    if (primary || first[8] == '1') {
      definition =
          'ALTER TABLE $table ADD CONSTRAINT ${dialect.quoteIdent(name)} '
          '${primary ? 'PRIMARY KEY' : 'UNIQUE'} $clustered ($keys)';
    } else {
      definition =
          'CREATE ${first[1] == '1' ? 'UNIQUE ' : ''}$clustered INDEX '
          '${dialect.quoteIdent(name)} ON $table ($keys)'
          '${included.isEmpty ? '' : ' INCLUDE ($included)'}'
          '${first[7] == null ? '' : ' WHERE ${first[7]}'}';
    }
    return IndexInfo(
      name: name,
      isUnique: first[1] == '1',
      isPrimary: primary,
      definition: definition,
    );
  }

  @override
  Future<List<ConstraintInfo>> listConstraints(
    String schema,
    String object,
  ) async {
    final table = _object(schema, object);
    final keys = await _select(
      'SELECT kc.name, kc.type, COL_NAME(ic.object_id, ic.column_id) '
      'FROM sys.key_constraints kc JOIN sys.index_columns ic '
      '  ON ic.object_id = kc.parent_object_id '
      '  AND ic.index_id = kc.unique_index_id '
      'WHERE kc.parent_object_id = OBJECT_ID(@o) '
      'ORDER BY kc.name, ic.key_ordinal',
      {'o': table},
    );
    final foreign = await _select(
      'SELECT fk.name, OBJECT_SCHEMA_NAME(fk.referenced_object_id), '
      'OBJECT_NAME(fk.referenced_object_id), '
      'COL_NAME(fkc.parent_object_id, fkc.parent_column_id), '
      'COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id), '
      'fk.delete_referential_action_desc, fk.update_referential_action_desc '
      'FROM sys.foreign_keys fk JOIN sys.foreign_key_columns fkc '
      '  ON fkc.constraint_object_id = fk.object_id '
      'WHERE fk.parent_object_id = OBJECT_ID(@o) '
      'ORDER BY fk.name, fkc.constraint_column_id',
      {'o': table},
    );
    final checks = await _select(
      'SELECT name, definition FROM sys.check_constraints '
      'WHERE parent_object_id = OBJECT_ID(@o) ORDER BY name',
      {'o': table},
    );

    Map<String, List<List<String?>>> group(List<List<String?>> rows) {
      final byName = <String, List<List<String?>>>{};
      for (final row in rows) {
        byName.putIfAbsent(row[0]!, () => []).add(row);
      }
      return byName;
    }

    String columns(List<List<String?>> parts, int index) =>
        [for (final p in parts) dialect.quoteIdent(p[index]!)].join(', ');
    String action(String? rule, String verb) =>
        rule == null || rule == 'NO_ACTION'
        ? ''
        : ' ON $verb ${rule.replaceAll('_', ' ')}';

    return [
      for (final MapEntry(key: name, value: parts) in group(keys).entries)
        ConstraintInfo(
          name: name,
          kind: parts.first[1]?.trim() == 'PK'
              ? ConstraintKind.primaryKey
              : ConstraintKind.unique,
          definition:
              '${parts.first[1]?.trim() == 'PK' ? 'PRIMARY KEY' : 'UNIQUE'} '
              '(${columns(parts, 2)})',
        ),
      for (final MapEntry(key: name, value: parts) in group(foreign).entries)
        ConstraintInfo(
          name: name,
          kind: ConstraintKind.foreignKey,
          referencedTable: '${parts.first[1]}.${parts.first[2]}',
          definition:
              'FOREIGN KEY (${columns(parts, 3)}) REFERENCES '
              '${_object(parts.first[1]!, parts.first[2]!)} '
              '(${columns(parts, 4)})'
              '${action(parts.first[5], 'DELETE')}'
              '${action(parts.first[6], 'UPDATE')}',
        ),
      for (final row in checks)
        ConstraintInfo(
          name: row[0]!,
          kind: ConstraintKind.check,
          definition: 'CHECK ${row[1] ?? '(…)'}',
        ),
    ];
  }

  @override
  Future<List<TriggerInfo>> listTriggers(String schema, String object) async =>
      [
        for (final row in await _select(
          'SELECT name, is_disabled, OBJECT_DEFINITION(object_id) '
          'FROM sys.triggers WHERE parent_id = OBJECT_ID(@o) ORDER BY name',
          {'o': _object(schema, object)},
        ))
          TriggerInfo(
            name: row[0]!,
            enabled: row[1] != '1',
            definition: row[2] ?? '-- The definition is encrypted or hidden',
          ),
      ];

  @override
  Future<List<PartitionInfo>> listPartitions(String s, String o) async =>
      const [];

  @override
  Future<List<RoutineInfo>> listRoutines(String schema) async => [
    for (final (i, row) in (await _select(
      'SELECT o.name, o.type, TYPE_NAME(p.user_type_id) '
      'FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id '
      'LEFT JOIN sys.parameters p '
      '  ON p.object_id = o.object_id AND p.parameter_id = 0 '
      "WHERE s.name = @s AND o.type IN ('P', 'FN', 'IF', 'TF', 'PC', 'FS', "
      "'FT') AND o.is_ms_shipped = 0 ORDER BY o.name",
      {'s': schema},
    )).indexed)
      RoutineInfo(
        id: i,
        name: row[0]!,
        arguments: '',
        kind: const {'P', 'PC'}.contains(row[1]?.trim())
            ? RoutineKind.procedure
            : RoutineKind.function,
        returnType: switch (row[1]?.trim()) {
          'IF' || 'TF' || 'FT' => 'TABLE',
          _ => row[2],
        },
        schema: schema,
      ),
  ];

  @override
  Future<String> routineDefinition(RoutineInfo routine) async {
    final rows = await _select('SELECT OBJECT_DEFINITION(OBJECT_ID(@o))', {
      'o': _object(routine.schema, routine.name),
    });
    final definition = rows.firstOrNull?.first;
    if (definition == null) {
      throw const DriverException(
        'The definition is hidden: it is encrypted, or viewing it needs '
        'VIEW DEFINITION permission',
      );
    }
    return definition.trim();
  }

  @override
  Future<String> ddl(String schema, String object) async {
    final name = _object(schema, object);
    final type = (await _select(
      'SELECT type FROM sys.objects WHERE object_id = OBJECT_ID(@o)',
      {'o': name},
    )).firstOrNull?.first?.trim();
    if (type == 'V') {
      final rows = await _select('SELECT OBJECT_DEFINITION(OBJECT_ID(@o))', {
        'o': name,
      });
      final text = rows.firstOrNull?.first?.trim();
      if (text == null) {
        throw const DriverException('The view definition is hidden');
      }
      return text.endsWith(';') ? text : '$text;';
    }
    if (type == 'SO') {
      final rows = await _select(
        'SELECT TYPE_NAME(user_type_id), start_value, increment, '
        'minimum_value, maximum_value, is_cycling '
        'FROM sys.sequences WHERE object_id = OBJECT_ID(@o)',
        {'o': name},
      );
      final r = rows.first;
      return 'CREATE SEQUENCE $name AS ${r[0]}\n'
          '  START WITH ${r[1]} INCREMENT BY ${r[2]}\n'
          '  MINVALUE ${r[3]} MAXVALUE ${r[4]}'
          '${r[5] == '1' ? ' CYCLE' : ' NO CYCLE'};';
    }

    final columns = await listColumns(schema, object);
    final constraints = await listConstraints(schema, object);
    final indexes = await listIndexes(schema, object);
    final triggers = await listTriggers(schema, object);
    final lines = [
      for (final c in columns)
        c.defaultValue?.startsWith('AS ') ?? false
            ? '  ${dialect.quoteIdent(c.name)} ${c.defaultValue}'
            : '  ${dialect.quoteIdent(c.name)} ${c.dataType}'
                  '${(c.defaultValue ?? '').contains('IDENTITY') ? ' IDENTITY' : ''}'
                  '${c.nullable ? ' NULL' : ' NOT NULL'}'
                  '${_defaultOf(c.defaultValue)}',
      for (final k in constraints)
        '  CONSTRAINT ${dialect.quoteIdent(k.name)} ${k.definition}',
    ];
    final buffer = StringBuffer('CREATE TABLE $name (\n')
      ..write(lines.join(',\n'))
      ..write('\n);');
    for (final index in indexes) {
      if (index.definition.startsWith('CREATE')) {
        buffer.write('\n\n${index.definition};');
      }
    }
    for (final trigger in triggers) {
      buffer.write('\nGO\n\n${trigger.definition.trim()}');
    }
    return buffer.toString();
  }

  /// The DEFAULT clause from [ColumnInfo.defaultValue], without IDENTITY.
  static String _defaultOf(String? value) {
    final text = (value ?? '').replaceAll('IDENTITY', '').trim();
    return text.isEmpty ? '' : ' DEFAULT $text';
  }

  Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on DriverException {
      rethrow;
    } on MssqlException catch (e) {
      throw DriverException(e.message, code: '${e.errorCode}');
    } on SocketException catch (e) {
      throw DriverException(
        'Cannot reach ${config.host}:${config.port} — '
        '${e.osError?.message ?? e.message}',
      );
    } on TimeoutException {
      throw DriverException(
        'Timed out connecting to ${config.host}:${config.port}',
      );
    } on HandshakeException catch (e) {
      throw DriverException(
        'TLS handshake failed: ${e.message}. With a self-signed server '
        'certificate, set TLS to "Require (no verification)".',
      );
    } on StateError catch (e) {
      throw DriverException(e.message);
    }
  }
}

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}
