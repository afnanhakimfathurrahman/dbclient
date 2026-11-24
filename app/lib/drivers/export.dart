import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'driver.dart';
import 'postgres/postgres_sql.dart' show pgArrayLiteral;
import 'sql_dialect.dart';
import 'value_format.dart';

enum ExportFormat {
  csv('CSV', 'Comma-separated values (.csv)', 'csv', 'text/csv'),
  json('JSON', 'Structured JSON objects (.json)', 'json', 'application/json'),
  markdown(
    'Markdown',
    'GitHub Flavored Markdown table (.md)',
    'md',
    'text/markdown',
  ),
  tsv(
    'TSV',
    'Tab-separated for spreadsheets (.tsv)',
    'tsv',
    'text/tab-separated-values',
  ),
  sql('SQL', 'INSERT statements (.sql)', 'sql', 'application/sql');

  const ExportFormat(
    this.label,
    this.description,
    this.extension,
    this.mimeType,
  );
  final String label;
  final String description;
  final String extension;
  final String mimeType;
}

/// Serializes a [QueryResult] to text. Unlike the grid, values are never
/// truncated (bytea is written in full).
class ResultExporter {
  /// [tableName] is the INSERT target for [ExportFormat.sql], written as-is,
  /// so pass it already quoted (see [SqlDialect.qualifiedName]). [dialect]
  /// decides how SQL INSERTs quote names and values.
  static String export(
    QueryResult result,
    ExportFormat format, {
    String tableName = 'records',
    SqlDialect dialect = postgresDialect,
  }) {
    return switch (format) {
      ExportFormat.csv => toCsv(result),
      ExportFormat.json => toJson(result),
      ExportFormat.markdown => toMarkdown(result),
      ExportFormat.tsv => toTsv(result),
      ExportFormat.sql => toSql(result, tableName: tableName, dialect: dialect),
    };
  }

  /// [export] on a background isolate, so thousands of rows don't stall the
  /// UI. Falls back to this isolate if a value can't be sent.
  static Future<String> exportInBackground(
    QueryResult result,
    ExportFormat format, {
    String tableName = 'records',
    SqlDialect dialect = postgresDialect,
  }) => _inBackground(
    () => export(result, format, tableName: tableName, dialect: dialect),
  );

  /// Like [exportInBackground], as UTF-8 bytes for writing to a file; the
  /// encoding happens in the isolate too.
  static Future<Uint8List> exportBytesInBackground(
    QueryResult result,
    ExportFormat format, {
    String tableName = 'records',
    SqlDialect dialect = postgresDialect,
  }) => _inBackground(
    () => utf8.encode(
      export(result, format, tableName: tableName, dialect: dialect),
    ),
  );

  static Future<T> _inBackground<T>(T Function() work) async {
    try {
      return await Isolate.run(work);
    } on ArgumentError {
      // An unsendable value (the message is checked before the isolate
      // starts); do the work here instead.
      return work();
    }
  }

  /// [export] in pieces, row by row; joined, they are the same text. For
  /// writing to a file without building the whole text in memory.
  static Iterable<String> exportParts(
    QueryResult result,
    ExportFormat format, {
    String tableName = 'records',
    SqlDialect dialect = postgresDialect,
  }) sync* {
    final writer = ExportWriter(format, tableName: tableName, dialect: dialect);
    yield writer.begin(result.columns);
    for (final row in result.rows) {
      yield writer.row(row);
    }
    yield writer.end();
  }

  static String toCsv(QueryResult result) =>
      exportParts(result, ExportFormat.csv).join();

  /// [value] as one CSV field, quoted only when it has to be.
  static String escapeCsv(String value) {
    if (value.contains(',') ||
        value.contains('"') ||
        value.contains('\n') ||
        value.contains('\r')) {
      return '"${value.replaceAll('"', '""')}"';
    }
    return value;
  }

  static String toJson(QueryResult result, {bool pretty = true}) {
    final names = _uniqueNames(result.columns);
    final list = [
      for (final row in result.rows)
        {for (var i = 0; i < names.length; i++) names[i]: _jsonValue(row[i])},
    ];
    final encoder = pretty
        ? const JsonEncoder.withIndent('  ')
        : const JsonEncoder();
    return encoder.convert(list);
  }

  /// Converts a value to something [JsonEncoder] accepts, keeping numbers,
  /// booleans and JSON structures native.
  static Object? _jsonValue(Object? value) => switch (value) {
    null || bool() || int() || String() => value,
    double() => value.isFinite ? value : value.toString(),
    Map() => {
      for (final e in value.entries) e.key.toString(): _jsonValue(e.value),
    },
    Uint8List() => _text(value),
    List() => [for (final v in value) _jsonValue(v)],
    _ => _text(value),
  };

  /// Column names made unique (`id`, `id_2`…), since JSON object keys can't
  /// repeat and `SELECT a.id, b.id` is common.
  static List<String> _uniqueNames(List<ResultColumn> columns) {
    final seen = <String>{};
    return [
      for (final c in columns)
        () {
          var name = c.name;
          for (var n = 2; !seen.add(name); n++) {
            name = '${c.name}_$n';
          }
          return name;
        }(),
    ];
  }

  static String toMarkdown(QueryResult result) =>
      exportParts(result, ExportFormat.markdown).join();

  static String toTsv(QueryResult result) =>
      exportParts(result, ExportFormat.tsv).join();

  static String toSql(
    QueryResult result, {
    String tableName = 'records',
    SqlDialect dialect = postgresDialect,
  }) => exportParts(
    result,
    ExportFormat.sql,
    tableName: tableName,
    dialect: dialect,
  ).join();

  static String _sqlLiteral(
    Object? value,
    String dataType,
    SqlDialect dialect,
  ) => switch (value) {
    null => 'NULL',
    bool() => value ? 'TRUE' : 'FALSE',
    int() => '$value',
    double() => value.isFinite ? '$value' : dialect.quoteLiteral('$value'),
    // Postgres arrays decode to lists; JSON arrays are lists too, so only
    // array-typed columns get the '{…}' array literal.
    List() when dataType.endsWith('[]') => dialect.quoteLiteral(
      pgArrayLiteral(value),
    ),
    _ => dialect.quoteLiteral(_text(value)!),
  };

  /// Full, untruncated text of a value; null for SQL NULL.
  static String? _text(Object? value) =>
      formatValue(value, maxBytes: value is Uint8List ? value.length : 64);
}

/// Builds an export piece by piece, for results that arrive (or are
/// written) a row at a time: [begin] once with the columns, [row] for each
/// row, then [end]. Joined, the pieces are [ResultExporter.export]'s text.
class ExportWriter {
  ExportWriter(
    this.format, {
    this.tableName = 'records',
    this.dialect = postgresDialect,
  });

  final ExportFormat format;
  final String tableName;
  final SqlDialect dialect;

  List<ResultColumn> _columns = const [];
  List<String> _names = const [];
  String _quotedColumns = '';
  int _rows = 0;

  /// Rows written so far.
  int get rows => _rows;

  static const _json = JsonEncoder.withIndent('  ');

  static String _markdownCell(String text) => text
      .replaceAll('|', '\\|')
      .replaceAll('\r\n', ' ')
      .replaceAll('\n', ' ')
      .replaceAll('\r', ' ');

  static String _tsvCell(String text) =>
      text.replaceAll(RegExp(r'[\t\r\n]+'), ' ');

  String begin(List<ResultColumn> columns) {
    _columns = columns;
    switch (format) {
      case ExportFormat.csv:
        return columns.map((c) => ResultExporter.escapeCsv(c.name)).join(',');
      case ExportFormat.tsv:
        return columns.map((c) => _tsvCell(c.name)).join('\t');
      case ExportFormat.markdown:
        if (columns.isEmpty) return '';
        return '| ${columns.map((c) => _markdownCell(c.name)).join(' | ')} |\n'
            '| ${columns.map((_) => '---').join(' | ')} |';
      case ExportFormat.json:
        _names = ResultExporter._uniqueNames(columns);
        return '';
      case ExportFormat.sql:
        _quotedColumns = columns
            .map((c) => dialect.quoteIdent(c.name))
            .join(', ');
        return '';
    }
  }

  String row(List<Object?> row) {
    final first = _rows++ == 0;
    String text(Object? v) => ResultExporter._text(v) ?? '';
    switch (format) {
      case ExportFormat.csv:
        return '\n${row.map((v) => ResultExporter.escapeCsv(text(v))).join(',')}';
      case ExportFormat.tsv:
        return '\n${row.map((v) => _tsvCell(text(v))).join('\t')}';
      case ExportFormat.markdown:
        if (_columns.isEmpty) return '';
        final cells = row.map(
          (v) => _markdownCell(ResultExporter._text(v) ?? 'NULL'),
        );
        return '\n| ${cells.join(' | ')} |';
      case ExportFormat.json:
        final object = {
          for (var i = 0; i < _names.length; i++)
            _names[i]: ResultExporter._jsonValue(row[i]),
        };
        return '${first ? '[\n  ' : ',\n  '}'
            '${_json.convert(object).replaceAll('\n', '\n  ')}';
      case ExportFormat.sql:
        final values = [
          for (final (i, v) in row.indexed)
            ResultExporter._sqlLiteral(v, _columns[i].dataType, dialect),
        ];
        return '${first ? '' : '\n'}INSERT INTO $tableName ($_quotedColumns) '
            'VALUES (${values.join(', ')});';
    }
  }

  String end() => switch (format) {
    ExportFormat.json => _rows == 0 ? '[]' : '\n]',
    _ => '',
  };
}
