/// DBeaver-style filter for the Data tab: the user types a WHERE condition
/// (optionally followed by ORDER BY) and the table is re-queried with it.
library;

import '../drivers/driver.dart';
import '../drivers/sql_dialect.dart';

final _orderBy = RegExp(r'\border\s+by\b', caseSensitive: false);
final _leadingWhere = RegExp(r'^where\b\s*', caseSensitive: false);
final _trailingSemicolons = RegExp(r'[\s;]+$');

/// [filter] without a leading WHERE, trailing semicolons or surrounding
/// whitespace; empty means no filter.
String normalizeFilter(String filter) => filter
    .trim()
    .replaceFirst(_leadingWhere, '')
    .replaceFirst(_trailingSemicolons, '');

/// The Data tab query: `SELECT *` from the table, filtered by [filter] (a
/// WHERE condition, an `ORDER BY …` clause, or a condition followed by
/// one), at most [limit] rows (every row when null).
String buildSelectSql(
  SqlDialect dialect,
  String schema,
  String table, {
  String filter = '',
  required int? limit,
}) {
  final clause = normalizeFilter(filter);
  final buffer = StringBuffer(
    '${dialect.selectAll(limit: limit)} '
    'FROM ${dialect.qualifiedName(schema, table)}',
  );
  if (clause.isNotEmpty) {
    buffer.write(clause.startsWith(_orderBy) ? ' ' : ' WHERE ');
    // On its own line so a trailing "-- comment" can't swallow the LIMIT.
    buffer.write('$clause\n');
  } else {
    buffer.write(' ');
  }
  if (limit != null) buffer.write(dialect.limitClause(limit) ?? '');
  return buffer.toString().trimRight();
}

/// `column = value` (or `<>`) for "Filter by value"; NULL uses IS [NOT] NULL.
String valueCondition(
  SqlDialect dialect,
  ResultColumn column,
  Object? value, {
  bool exclude = false,
}) {
  final name = dialect.quoteIdent(column.name);
  if (value == null) return '$name IS ${exclude ? 'NOT ' : ''}NULL';
  final literal = dialect.typedLiteral(
    dialect.editText(value, column.dataType),
    column.dataType,
  );
  return '$name ${exclude ? '<>' : '='} $literal';
}

/// [filter] narrowed by [condition] (AND), keeping any ORDER BY at the end.
String addCondition(String filter, String condition) {
  final clause = normalizeFilter(filter);
  final order = _orderBy.allMatches(clause).lastOrNull;
  final where = (order == null ? clause : clause.substring(0, order.start))
      .trim();
  final orderBy = order == null ? '' : ' ${clause.substring(order.start)}';
  if (where.isEmpty) return '$condition$orderBy';
  return '($where) AND $condition$orderBy';
}

final _sortTerm = RegExp(r'^(.+?)(?:\s+(asc|desc))?$', caseSensitive: false);

/// [filter] with its ORDER BY replaced by `ORDER BY [orderBy]`, or dropped
/// when [orderBy] is null; the WHERE condition is kept.
String withOrderBy(String filter, String? orderBy) {
  final clause = normalizeFilter(filter);
  final order = _orderBy.allMatches(clause).lastOrNull;
  final where = (order == null ? clause : clause.substring(0, order.start))
      .trim();
  if (orderBy == null) return where;
  if (where.isEmpty) return 'ORDER BY $orderBy';
  // A line comment in the condition would swallow a same-line ORDER BY.
  final apart = where.contains('--') || where.contains('#') ? '\n' : ' ';
  return '$where${apart}ORDER BY $orderBy';
}

/// `ORDER BY` term sorting by [column] for a header click.
String columnOrderBy(SqlDialect dialect, String column, bool ascending) =>
    '${dialect.quoteIdent(column)}${ascending ? '' : ' DESC'}';

/// The column of [columns] that [filter] sorts by alone, and whether
/// ascending; null without an ORDER BY or for any other ordering.
(int column, bool ascending)? sortedColumn(
  SqlDialect dialect,
  String filter,
  List<ResultColumn> columns,
) {
  final clause = normalizeFilter(filter);
  final order = _orderBy.allMatches(clause).lastOrNull;
  if (order == null) return null;
  final term = clause.substring(order.end).trim();
  final match = _sortTerm.firstMatch(term);
  if (match == null) return null;
  final name = match[1]!.trim();
  final ascending = match[2]?.toLowerCase() != 'desc';
  for (final (i, column) in columns.indexed) {
    final quoted = dialect.quoteIdent(column.name);
    if (name == quoted ||
        name == column.name ||
        (quoted == column.name &&
            name.toLowerCase() == column.name.toLowerCase())) {
      return (i, ascending);
    }
  }
  return null;
}
