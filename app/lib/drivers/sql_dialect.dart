/// How an engine spells identifiers and values in generated SQL (data
/// preview, row edits, "Query in SQL editor").
library;

import 'dart:typed_data';

import 'postgres/postgres_sql.dart' as pg;
import 'value_format.dart';

abstract class SqlDialect {
  const SqlDialect();

  String quoteIdent(String name);

  String qualifiedName(String schema, String name) =>
      '${quoteIdent(schema)}.${quoteIdent(name)}';

  String quoteLiteral(String text);

  /// A literal for a column of [dataType] from input text; null is NULL.
  String typedLiteral(String? text, String dataType);

  /// Text a user edits for a loaded value; null for NULL.
  String? editText(Object? value, String dataType);

  /// `SELECT *` of a query that returns at most [limit] rows (every row
  /// when null); SQL Server puts the limit here as TOP.
  String selectAll({int? limit}) => 'SELECT *';

  /// The clause ending a query to return at most [limit] rows; null when
  /// [selectAll] already limits it.
  String? limitClause(int limit) => 'LIMIT $limit';
}

/// PostgreSQL: "identifiers" and typed literals ('42'::integer).
class PostgresDialect extends SqlDialect {
  const PostgresDialect();

  @override
  String quoteIdent(String name) => pg.quoteIdent(name);

  @override
  String quoteLiteral(String text) => pg.quoteLiteral(text);

  @override
  String typedLiteral(String? text, String dataType) =>
      pg.pgTypedLiteral(text, dataType);

  @override
  String? editText(Object? value, String dataType) =>
      pg.pgEditText(value, dataType);
}

/// ClickHouse: double-quoted identifiers like PostgreSQL, but string
/// literals treat backslash as an escape.
class ClickHouseDialect extends PostgresDialect {
  const ClickHouseDialect();

  @override
  String quoteLiteral(String text) =>
      "'${text.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'";

  @override
  String typedLiteral(String? text, String dataType) =>
      text == null ? 'NULL' : quoteLiteral(text);
}

/// MySQL and MariaDB: `backtick` identifiers; string literals escape
/// backslashes (the default sql_mode); the server converts strings to the
/// column's type, so no casts are needed.
class MySqlDialect extends SqlDialect {
  const MySqlDialect();

  @override
  String quoteIdent(String name) => '`${name.replaceAll('`', '``')}`';

  @override
  String quoteLiteral(String text) =>
      "'${text.replaceAll(r'\', r'\\').replaceAll("'", "''")}'";

  /// Values arrive as text and MySQL converts strings to the column type.
  @override
  String typedLiteral(String? text, String dataType) =>
      text == null ? 'NULL' : quoteLiteral(text);

  @override
  String? editText(Object? value, String dataType) => switch (value) {
    null => null,
    Uint8List() => formatValue(value, maxBytes: value.length),
    // MySQL DATETIME has no zone and no "T".
    DateTime() =>
      value.toIso8601String().replaceFirst('T', ' ').replaceFirst('Z', ''),
    _ => formatValue(value),
  };
}

/// SQL Server: [bracketed] identifiers, N'unicode' strings, 0x binary. The
/// server converts strings to the column's type, so no casts are needed.
class SqlServerDialect extends SqlDialect {
  const SqlServerDialect();

  @override
  String quoteIdent(String name) => '[${name.replaceAll(']', ']]')}]';

  @override
  String quoteLiteral(String text) => "N'${text.replaceAll("'", "''")}'";

  @override
  String typedLiteral(String? text, String dataType) {
    if (text == null) return 'NULL';
    final type = dataType.toLowerCase();
    if ((type.contains('binary') || type == 'image') &&
        RegExp(r'^0x[0-9a-fA-F]*$').hasMatch(text)) {
      return text;
    }
    return quoteLiteral(text);
  }

  @override
  String? editText(Object? value, String dataType) => switch (value) {
    null => null,
    Uint8List() => _hex(value, prefix: '0x'),
    // Readable by every date type, without the "T" and "Z".
    DateTime() =>
      value.toIso8601String().replaceFirst('T', ' ').replaceFirst('Z', ''),
    bool() => value ? '1' : '0',
    _ => formatValue(value),
  };

  @override
  String selectAll({int? limit}) =>
      limit == null ? 'SELECT *' : 'SELECT TOP ($limit) *';

  @override
  String? limitClause(int limit) => null;
}

/// Oracle: "QUOTED" identifiers (names are stored in upper case) and
/// explicit conversions for dates and numbers, so values don't depend on
/// the session's NLS formats.
class OracleDialect extends SqlDialect {
  const OracleDialect();

  @override
  String quoteIdent(String name) => '"${name.replaceAll('"', '""')}"';

  @override
  String quoteLiteral(String text) => "'${text.replaceAll("'", "''")}'";

  static const _dateFormat = 'YYYY-MM-DD HH24:MI:SS';

  @override
  String typedLiteral(String? text, String dataType) {
    if (text == null) return 'NULL';
    final type = dataType.toUpperCase();
    final literal = quoteLiteral(text);
    if (type.startsWith('TIMESTAMP') && type.contains('TIME ZONE')) {
      return "TO_TIMESTAMP_TZ($literal, '$_dateFormat.FF TZH:TZM')";
    }
    if (type.startsWith('TIMESTAMP')) {
      return "TO_TIMESTAMP($literal, '$_dateFormat.FF')";
    }
    if (type == 'DATE') return "TO_DATE($literal, '$_dateFormat')";
    if (type.startsWith('RAW') || type == 'BLOB' || type == 'LONG RAW') {
      return 'HEXTORAW($literal)';
    }
    // A bare number, as a quoted one is read with the NLS decimal mark.
    if ((type.startsWith('NUMBER') ||
            type.startsWith('FLOAT') ||
            type.startsWith('BINARY_') ||
            type.startsWith('INTEGER')) &&
        num.tryParse(text) != null) {
      return text;
    }
    return literal;
  }

  @override
  String? editText(Object? value, String dataType) {
    final type = dataType.toUpperCase();
    return switch (value) {
      null => null,
      Uint8List() => _hex(value),
      DateTime() when type == 'DATE' => _timestamp(value, withFraction: false),
      DateTime() when type.contains('TIME ZONE') =>
        '${_timestamp(value.toUtc(), withFraction: true)} +00:00',
      DateTime() => _timestamp(value, withFraction: true),
      _ => formatValue(value),
    };
  }

  /// `YYYY-MM-DD HH:MM:SS[.ffffff]`, matching the formats of
  /// [typedLiteral].
  static String _timestamp(DateTime d, {required bool withFraction}) {
    String pad(int n, [int width = 2]) => '$n'.padLeft(width, '0');
    final base =
        '${pad(d.year, 4)}-${pad(d.month)}-${pad(d.day)} '
        '${pad(d.hour)}:${pad(d.minute)}:${pad(d.second)}';
    if (!withFraction) return base;
    final micros = d.millisecond * 1000 + d.microsecond;
    return '$base.${pad(micros, 6)}';
  }

  @override
  String? limitClause(int limit) => 'FETCH FIRST $limit ROWS ONLY';
}

String _hex(Uint8List bytes, {String prefix = ''}) =>
    prefix +
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

const postgresDialect = PostgresDialect();
