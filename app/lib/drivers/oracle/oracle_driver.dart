import 'dart:async';
import 'dart:io';

import 'package:oracledb/oracledb.dart';

import '../driver.dart';
import '../serial_queue.dart';
import '../sql_dialect.dart';

/// Oracle Database 12c and later via the pure-Dart oracledb package (thin
/// mode, no Oracle Client). The connection's database is the service name,
/// and schemas are the database's (non-Oracle-maintained) users.
///
/// Statements are committed as they run, like the other engines here. Two
/// connections as elsewhere; a connection takes one request at a time, so
/// metadata requests queue. The thin protocol offers no cancel here, so
/// Cancel closes the statement connection and the next statement opens a
/// new one.
class OracleDriver implements SqlDriver {
  OracleDriver(this.config);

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
  SqlDialect get dialect => const OracleDialect();

  static const _timeout = Duration(seconds: 20);
  static const _fetchSize = 200;

  String? _password;
  OracleConnection? _query;
  OracleConnection? _meta;
  String? _querySid;
  String? _metaSid;
  final _metaQueue = SerialQueue();
  final _queryQueue = SerialQueue();
  bool _running = false;
  bool _cancelled = false;

  Future<OracleConnection> _open() => OracleConnection.connect(
    '${config.host}:${config.port}/${config.database}',
    user: config.username,
    password: _password ?? '',
    timeout: _timeout,
    tls: config.tlsMode == TlsMode.disable
        ? null
        : TlsConfig.enabled(
            verifyCertificate: config.tlsMode == TlsMode.verifyFull,
          ),
  );

  static Future<String?> _sid(OracleConnection connection) async {
    final result = await connection.execute(
      "SELECT SYS_CONTEXT('USERENV', 'SID') FROM dual",
    );
    return result.rows.firstOrNull?.toList().first?.toString();
  }

  OracleConnection get _metaConn {
    final meta = _meta;
    if (meta == null || !meta.isConnected) {
      throw const DriverException('Not connected');
    }
    return meta;
  }

  /// The statement connection, reopened after a cancel.
  Future<OracleConnection> _queryConn() async {
    final query = _query;
    if (query != null && query.isConnected) return query;
    if (_meta == null) throw const DriverException('Not connected');
    final opened = await _open();
    _query = opened;
    _querySid = await _sid(opened);
    return opened;
  }

  @override
  Future<void> connect(String? password) => _guard(() async {
    _password = password;
    _meta = await _open();
    _metaSid = await _sid(_meta!);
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
    await _select('SELECT 1 FROM dual');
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

  /// SQL statements take no terminating semicolon (ORA-00933), but PL/SQL
  /// blocks end with `END;`.
  static String _statementText(String sql) {
    final text = sql.trim();
    if (_plsql.hasMatch(text)) return text;
    return text.replaceFirst(RegExp(r'[\s;]+$'), '');
  }

  static final _plsql = RegExp(
    r'^(BEGIN|DECLARE|CREATE\s+(OR\s+REPLACE\s+)?((NON)?EDITIONABLE\s+)?'
    r'(PROCEDURE|FUNCTION|PACKAGE|TRIGGER|TYPE))\b',
    caseSensitive: false,
  );

  @override
  Future<QueryResult> execute(String sql, {int maxRows = 10000}) =>
      _queryQueue.run(
        () => _statement(() async {
          final watch = Stopwatch()..start();
          final connection = await _queryConn();
          final text = _statementText(sql);
          if (!isRowQuery(text)) {
            final result = await connection.execute(text);
            await connection.commit();
            return QueryResult(
              columns: [
                for (final c in result.columns)
                  ResultColumn(name: c.name, dataType: _typeOf(c)),
              ],
              rows: [for (final row in result.rows) row.toList()],
              affectedRows: result.rowsAffected ?? 0,
              elapsed: watch.elapsed,
              truncated: false,
            );
          }

          final result = await connection.execute(
            text,
            null,
            const OracleExecuteOptions(resultSet: true, fetchSize: _fetchSize),
          );
          final cursor = result.resultSet!;
          final rows = <List<Object?>>[];
          final budget = RowBudget(maxRows: maxRows);
          var truncated = false;
          try {
            while (!truncated) {
              final batch = await cursor.getRows(_fetchSize);
              if (batch.isEmpty) break;
              for (final row in batch) {
                if (budget.full) {
                  truncated = true;
                  break;
                }
                final values = row.toList();
                rows.add(values);
                budget.add(values);
              }
            }
          } finally {
            await cursor.close();
          }
          return QueryResult(
            columns: [
              for (final c in cursor.columns)
                ResultColumn(name: c.name, dataType: _typeOf(c)),
            ],
            rows: rows,
            affectedRows: 0,
            elapsed: watch.elapsed,
            truncated: truncated,
          );
        }),
      );

  @override
  Future<int> executeStream(
    String sql, {
    required void Function(List<ResultColumn> columns) onColumns,
    required FutureOr<void> Function(List<Object?> row) onRow,
  }) => _queryQueue.run(
    () => _statement(() async {
      final connection = await _queryConn();
      final result = await connection.execute(
        _statementText(sql),
        null,
        const OracleExecuteOptions(resultSet: true, fetchSize: _fetchSize),
      );
      final cursor = result.resultSet!;
      var count = 0;
      try {
        onColumns([
          for (final c in cursor.columns)
            ResultColumn(name: c.name, dataType: _typeOf(c)),
        ]);
        while (true) {
          final batch = await cursor.getRows(_fetchSize);
          if (batch.isEmpty) break;
          for (final row in batch) {
            await onRow(row.toList());
            count++;
          }
        }
      } finally {
        await cursor.close();
      }
      return count;
    }),
  );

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

  static String _typeOf(ColumnMetadata c) {
    final national = c.csfrm == 2;
    return switch (c.oracleType) {
      1 || 9 => national ? 'NVARCHAR2' : 'VARCHAR2',
      96 => national ? 'NCHAR' : 'CHAR',
      2 => 'NUMBER',
      3 => 'INTEGER',
      4 => 'FLOAT',
      100 => 'BINARY_FLOAT',
      101 => 'BINARY_DOUBLE',
      8 => 'LONG',
      11 || 208 => 'ROWID',
      12 => 'DATE',
      23 => 'RAW',
      24 => 'LONG RAW',
      112 => national ? 'NCLOB' : 'CLOB',
      113 => 'BLOB',
      114 => 'BFILE',
      119 => 'JSON',
      127 => 'VECTOR',
      180 => 'TIMESTAMP',
      181 => 'TIMESTAMP WITH TIME ZONE',
      231 => 'TIMESTAMP WITH LOCAL TIME ZONE',
      182 => 'INTERVAL YEAR TO MONTH',
      183 => 'INTERVAL DAY TO SECOND',
      252 => 'BOOLEAN',
      102 => 'CURSOR',
      _ => 'type ${c.oracleType}',
    };
  }

  // Sessions ----------------------------------------------------------------

  /// Needs read access to V$SESSION (SELECT_CATALOG_ROLE, or a grant).
  @override
  Future<List<SessionInfo>> listSessions() async {
    final rows = await _select(
      "SELECT s.sid || ',' || s.serial#, s.username, s.machine, s.program, "
      's.status, s.event, s.wait_class, s.last_call_et, s.blocking_session, '
      'q.sql_text, s.schemaname, s.sid '
      'FROM v\$session s LEFT JOIN v\$sql q '
      '  ON q.sql_id = s.sql_id AND q.child_number = s.sql_child_number '
      "WHERE s.type = 'USER' "
      "ORDER BY CASE WHEN s.status = 'ACTIVE' THEN 0 ELSE 1 END, "
      's.last_call_et DESC',
    );
    final idBySid = {for (final row in rows) row[11]: row[0]!};
    final own = {_querySid, _metaSid};
    return [
      for (final row in rows)
        SessionInfo(
          id: row[0]!,
          user: row[1] ?? '',
          client: row[2] ?? '',
          application: row[3] ?? '',
          database: row[10] ?? '',
          state: row[4] == 'ACTIVE' ? 'active' : 'idle',
          waitingOn: row[4] == 'ACTIVE' && row[6] != 'Idle' ? row[5] ?? '' : '',
          duration: Duration(seconds: int.tryParse(row[7] ?? '') ?? 0),
          blockedBy: [?idBySid[row[8]]],
          query: row[9] ?? '',
          own: own.contains(row[11]),
        ),
    ];
  }

  @override
  Future<List<LockInfo>> listLocks() async => [
    for (final row in await _select(
      "SELECT s.sid || ',' || s.serial#, l.type, "
      'DECODE(GREATEST(l.lmode, l.request), 1, \'NULL\', 2, \'ROW SHARE\', '
      "3, 'ROW EXCLUSIVE', 4, 'SHARE', 5, 'SHARE ROW EXCLUSIVE', "
      "6, 'EXCLUSIVE', 'NONE'), CASE WHEN l.lmode > 0 THEN 1 ELSE 0 END, "
      "NVL2(o.object_name, o.owner || '.' || o.object_name, "
      "l.type || ' ' || l.id1) "
      'FROM v\$lock l JOIN v\$session s ON s.sid = l.sid '
      "LEFT JOIN all_objects o ON l.type = 'TM' AND o.object_id = l.id1 "
      "WHERE l.type IN ('TM', 'TX') AND s.type = 'USER'",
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
    if (!RegExp(r'^\d+,\d+$').hasMatch(id)) {
      throw DriverException('Not a session id: $id');
    }
    await _select(
      queryOnly
          ? "ALTER SYSTEM CANCEL SQL '$id'"
          : "ALTER SYSTEM KILL SESSION '$id' IMMEDIATE",
    );
  }

  /// DML runs in one transaction. Oracle commits implicitly around DDL
  /// (CREATE, ALTER…), so schema changes can't be rolled back.
  @override
  Future<void> executeAll(List<String> statements) => _queryQueue.run(
    () => _guard(() async {
      final connection = await _queryConn();
      try {
        for (final sql in statements) {
          await connection.execute(_statementText(sql));
        }
        await connection.commit();
      } catch (_) {
        try {
          await connection.rollback();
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
    Map<String, Object?>? binds,
  ]) => _metaQueue.run(
    () => _guard(() async {
      final result = await _metaConn.execute(sql, binds);
      return [
        for (final row in result.rows)
          [for (final v in row.toList()) v?.toString()],
      ];
    }),
  );

  Map<String, Object?> _on(String schema, String object) => {
    's': schema,
    't': object,
  };

  @override
  Future<List<String>> listSchemas() async {
    try {
      return [
        for (final row in await _select(
          "SELECT username FROM all_users WHERE oracle_maintained = 'N' "
          'ORDER BY username',
        ))
          row[0]!,
      ];
    } on DriverException {
      // Before 12c there's no ORACLE_MAINTAINED: the user's own schema.
      return [config.username.toUpperCase()];
    }
  }

  @override
  Future<List<DbObject>> listObjects(String schema) async {
    final rows = await _select(
      'SELECT object_name, object_type FROM all_objects '
      "WHERE owner = :s AND object_type IN ('TABLE', 'VIEW', "
      "'MATERIALIZED VIEW', 'SEQUENCE') AND secondary = 'N' "
      "AND object_name NOT LIKE 'BIN\$%' ORDER BY object_name",
      {'s': schema},
    );
    // A materialized view is listed twice: as itself and as its table.
    final kinds = <String, DbObjectKind>{};
    for (final row in rows) {
      final kind = switch (row[1]) {
        'VIEW' => DbObjectKind.view,
        'MATERIALIZED VIEW' => DbObjectKind.materializedView,
        'SEQUENCE' => DbObjectKind.sequence,
        _ => DbObjectKind.table,
      };
      if (kinds[row[0]!] != DbObjectKind.materializedView) {
        kinds[row[0]!] = kind;
      }
    }
    return [
      for (final MapEntry(key: name, value: kind) in kinds.entries)
        DbObject(schema: schema, name: name, kind: kind),
    ];
  }

  /// `VARCHAR2(50 CHAR)`, `NUMBER(10,2)`, `RAW(16)`… from ALL_TAB_COLUMNS.
  static String _declaredType(List<String?> row) {
    final type = row[1] ?? '';
    final length = row[2];
    final chars = row[3];
    final precision = row[5];
    final scale = row[6];
    switch (type) {
      case 'VARCHAR2' || 'CHAR':
        return '$type(${row[4] == 'C' ? '$chars CHAR' : length})';
      case 'NVARCHAR2' || 'NCHAR':
        return '$type($chars)';
      case 'RAW':
        return '$type($length)';
      case 'NUMBER' when precision != null:
        return scale == null || scale == '0'
            ? 'NUMBER($precision)'
            : 'NUMBER($precision,$scale)';
      case 'NUMBER' when scale == '0':
        return 'INTEGER';
      default:
        return type;
    }
  }

  @override
  Future<List<ColumnInfo>> listColumns(String schema, String object) async => [
    for (final row in await _select(
      'SELECT c.column_name, c.data_type, c.data_length, c.char_length, '
      'c.char_used, c.data_precision, c.data_scale, c.nullable, '
      'c.data_default, c.identity_column, '
      '(SELECT 1 FROM all_cons_columns cc JOIN all_constraints k '
      '   ON k.owner = cc.owner AND k.constraint_name = cc.constraint_name '
      "   WHERE k.constraint_type = 'P' AND k.owner = c.owner "
      '   AND k.table_name = c.table_name AND cc.column_name = c.column_name '
      '   AND ROWNUM = 1), m.comments '
      'FROM all_tab_columns c LEFT JOIN all_col_comments m '
      '  ON m.owner = c.owner AND m.table_name = c.table_name '
      '  AND m.column_name = c.column_name '
      'WHERE c.owner = :s AND c.table_name = :t ORDER BY c.column_id',
      _on(schema, object),
    ))
      ColumnInfo(
        name: row[0]!,
        dataType: _declaredType(row),
        nullable: row[7] == 'Y',
        defaultValue: row[9] == 'YES'
            ? 'GENERATED AS IDENTITY'
            : row[8]?.trim().nullIfEmpty,
        isPrimaryKey: row[10] == '1',
        comment: row[11],
      ),
  ];

  @override
  Future<List<IndexInfo>> listIndexes(String schema, String object) async {
    final rows = await _select(
      'SELECT i.index_name, i.uniqueness, ic.column_name, ic.descend, '
      'i.index_type, CASE WHEN EXISTS (SELECT 1 FROM all_constraints k '
      '  WHERE k.owner = i.table_owner AND k.table_name = i.table_name '
      "  AND k.index_name = i.index_name AND k.constraint_type = 'P') "
      'THEN 1 ELSE 0 END, i.owner '
      'FROM all_indexes i JOIN all_ind_columns ic '
      '  ON ic.index_owner = i.owner AND ic.index_name = i.index_name '
      'WHERE i.table_owner = :s AND i.table_name = :t '
      'ORDER BY i.index_name, ic.column_position',
      _on(schema, object),
    );
    final byName = <String, List<List<String?>>>{};
    for (final row in rows) {
      byName.putIfAbsent(row[0]!, () => []).add(row);
    }
    final table = dialect.qualifiedName(schema, object);
    return [
      for (final MapEntry(key: name, value: parts) in byName.entries)
        IndexInfo(
          name: name,
          isUnique: parts.first[1] == 'UNIQUE',
          isPrimary: parts.first[5] == '1',
          definition:
              'CREATE ${switch ((parts.first[1], parts.first[4])) {
                ('UNIQUE', _) => 'UNIQUE ',
                (_, 'BITMAP') => 'BITMAP ',
                _ => '',
              }}INDEX ${dialect.qualifiedName(parts.first[6]!, name)} '
              'ON $table (${[for (final p in parts) '${dialect.quoteIdent(p[2]!)}${p[3] == 'DESC' ? ' DESC' : ''}'].join(', ')})',
        ),
    ];
  }

  @override
  Future<List<ConstraintInfo>> listConstraints(
    String schema,
    String object,
  ) async {
    final rows = await _select(
      'SELECT k.constraint_name, k.constraint_type, cc.column_name, '
      'r.owner, r.table_name, rc.column_name, k.delete_rule, '
      'k.search_condition_vc '
      'FROM all_constraints k '
      'LEFT JOIN all_cons_columns cc '
      '  ON cc.owner = k.owner AND cc.constraint_name = k.constraint_name '
      'LEFT JOIN all_constraints r '
      '  ON r.owner = k.r_owner AND r.constraint_name = k.r_constraint_name '
      'LEFT JOIN all_cons_columns rc ON rc.owner = r.owner '
      '  AND rc.constraint_name = r.constraint_name '
      '  AND rc.position = cc.position '
      'WHERE k.owner = :s AND k.table_name = :t '
      "AND k.constraint_type IN ('P', 'U', 'R', 'C') "
      'ORDER BY k.constraint_name, cc.position',
      _on(schema, object),
    );
    final byName = <String, List<List<String?>>>{};
    for (final row in rows) {
      byName.putIfAbsent(row[0]!, () => []).add(row);
    }
    String columns(List<List<String?>> parts, int index) => {
      for (final p in parts)
        if (p[index] != null) dialect.quoteIdent(p[index]!),
    }.join(', ');
    // NOT NULL columns show up as CHECK ("X" IS NOT NULL) constraints.
    final notNull = RegExp(r'^"[^"]+" IS NOT NULL$');

    return [
      for (final MapEntry(key: name, value: parts) in byName.entries)
        if (switch (parts.first[1]) {
              'P' => ConstraintKind.primaryKey,
              'U' => ConstraintKind.unique,
              'R' => ConstraintKind.foreignKey,
              'C' when !notNull.hasMatch(parts.first[7] ?? '') =>
                ConstraintKind.check,
              _ => null,
            }
            case final kind?)
          ConstraintInfo(
            name: name,
            kind: kind,
            referencedTable: kind == ConstraintKind.foreignKey
                ? '${parts.first[3]}.${parts.first[4]}'
                : null,
            definition: switch (kind) {
              ConstraintKind.primaryKey => 'PRIMARY KEY (${columns(parts, 2)})',
              ConstraintKind.unique => 'UNIQUE (${columns(parts, 2)})',
              ConstraintKind.check => 'CHECK (${parts.first[7] ?? '…'})',
              _ =>
                'FOREIGN KEY (${columns(parts, 2)}) REFERENCES '
                    '${dialect.qualifiedName(parts.first[3]!, parts.first[4]!)} '
                    '(${columns(parts, 5)})'
                    '${parts.first[6] == null || parts.first[6] == 'NO ACTION' ? '' : ' ON DELETE ${parts.first[6]}'}',
            },
          ),
    ];
  }

  @override
  Future<List<TriggerInfo>> listTriggers(String schema, String object) async =>
      [
        for (final row in await _select(
          'SELECT trigger_name, status, description, trigger_body '
          'FROM all_triggers WHERE table_owner = :s AND table_name = :t '
          'ORDER BY trigger_name',
          _on(schema, object),
        ))
          TriggerInfo(
            name: row[0]!,
            enabled: row[1] == 'ENABLED',
            definition:
                'CREATE OR REPLACE TRIGGER ${row[2]?.trim()}\n'
                '${row[3]?.trim() ?? ''}',
          ),
      ];

  @override
  Future<List<PartitionInfo>> listPartitions(String s, String o) async =>
      const [];

  /// Functions and procedures; packages are listed as procedures.
  @override
  Future<List<RoutineInfo>> listRoutines(String schema) async => [
    for (final (i, row) in (await _select(
      'SELECT o.object_name, o.object_type, a.data_type '
      'FROM all_objects o LEFT JOIN all_arguments a '
      '  ON a.owner = o.owner AND a.object_name = o.object_name '
      '  AND a.package_name IS NULL AND a.position = 0 '
      "WHERE o.owner = :s AND o.object_type IN ('FUNCTION', 'PROCEDURE', "
      "'PACKAGE') ORDER BY o.object_name",
      {'s': schema},
    )).indexed)
      RoutineInfo(
        id: i,
        name: row[0]!,
        arguments: '',
        kind: row[1] == 'FUNCTION'
            ? RoutineKind.function
            : RoutineKind.procedure,
        returnType: row[1] == 'PACKAGE' ? 'PACKAGE' : row[2],
        schema: schema,
      ),
  ];

  Future<String?> _metadataDdl(String type, String schema, String name) async {
    final rows = await _select(
      'SELECT DBMS_METADATA.GET_DDL(:k, :n, :s) FROM dual',
      {'k': type, 'n': name, 's': schema},
    );
    return rows.firstOrNull?.first?.trim();
  }

  @override
  Future<String> routineDefinition(RoutineInfo routine) async {
    final type = switch (routine) {
      RoutineInfo(returnType: 'PACKAGE') => 'PACKAGE',
      RoutineInfo(kind: RoutineKind.function) => 'FUNCTION',
      _ => 'PROCEDURE',
    };
    final ddl = await _metadataDdl(type, routine.schema, routine.name);
    if (ddl == null) {
      throw const DriverException('The definition is not available');
    }
    return ddl;
  }

  @override
  Future<String> ddl(String schema, String object) async {
    final types = await _select(
      'SELECT object_type FROM all_objects WHERE owner = :s '
      "AND object_name = :t AND object_type IN ('TABLE', 'VIEW', "
      "'MATERIALIZED VIEW', 'SEQUENCE')",
      _on(schema, object),
    );
    final type = types.any((r) => r[0] == 'MATERIALIZED VIEW')
        ? 'MATERIALIZED_VIEW'
        : types.firstOrNull?.first ?? 'TABLE';
    final parts = [await _metadataDdl(type, schema, object) ?? ''];
    if (type == 'TABLE') {
      for (final dependent in ['INDEX', 'COMMENT', 'TRIGGER']) {
        try {
          final rows = await _select(
            'SELECT DBMS_METADATA.GET_DEPENDENT_DDL(:k, :t, :s) FROM dual',
            {'k': dependent, 't': object, 's': schema},
          );
          if (rows.firstOrNull?.first?.trim() case final text?) {
            parts.add(text);
          }
        } on DriverException {
          // ORA-31608: the table has none.
        }
      }
    }
    return parts.where((p) => p.isNotEmpty).join('\n\n');
  }

  Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on DriverException {
      rethrow;
    } on OracleException catch (e) {
      throw DriverException(
        e.message,
        code: 'ORA-${'${e.errorCode}'.padLeft(5, '0')}',
      );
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
