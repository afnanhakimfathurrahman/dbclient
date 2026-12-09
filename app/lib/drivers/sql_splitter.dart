/// Splits a SQL script into statements on top-level semicolons.
///
/// Understands the PostgreSQL lexical rules that can hide a semicolon:
/// single-quoted strings (including E'' escapes), quoted identifiers,
/// dollar-quoted bodies, `--` line comments and nested `/* */` comments.
library;

import 'driver.dart';

class SqlStatement {
  const SqlStatement(this.text, this.start, this.end);

  /// Statement text, trimmed, without the trailing semicolon.
  final String text;

  /// Offsets into the original script covering the statement and its
  /// terminating semicolon (if any). Used to find the statement under the
  /// cursor.
  final int start;
  final int end;
}

/// Engine rules for statements that hold semicolons of their own.
enum SqlBlocks {
  /// Every top-level semicolon ends a statement.
  none,

  /// Oracle: a PL/SQL block (BEGIN, DECLARE, CREATE PROCEDURE, PACKAGE,
  /// TRIGGER, TYPE…) runs to a line holding only `/`, which also ends any
  /// other statement.
  plsql,

  /// SQL Server: a line holding only `GO` ends a batch. Procedure,
  /// function, trigger and view bodies and DECLARE / IF / WHILE / BEGIN
  /// scripts (whose variables only live for the batch) run to it.
  tsql,
}

final _plsqlBlock = RegExp(
  r'(BEGIN\b(?!\s*(;|$|TRAN|WORK))|DECLARE\b|CREATE\s+(OR\s+REPLACE\s+)?'
  r'((NON)?EDITIONABLE\s+)?(PROCEDURE|FUNCTION|PACKAGE|TRIGGER|TYPE)\b)',
  caseSensitive: false,
);
final _tsqlBlock = RegExp(
  r'((CREATE\s+(OR\s+ALTER\s+)?|ALTER\s+)(PROCEDURE|PROC|FUNCTION|TRIGGER|'
  r'VIEW)\b|BEGIN\b(?!\s*(TRAN|TRANSACTION|DISTRIBUTED)\b)|DECLARE\b|IF\b|'
  r'WHILE\b)',
  caseSensitive: false,
);
final _slashLine = RegExp(r'[ \t]*/[ \t]*(\r?\n|$)');
final _goLine = RegExp(
  r'[ \t]*GO([ \t]+\d+)?[ \t]*(\r?\n|$)',
  caseSensitive: false,
);

List<SqlStatement> splitSql(
  String script, {
  SqlBlocks blocks = SqlBlocks.none,
}) {
  final statements = <SqlStatement>[];
  var segmentStart = 0;
  var i = 0;
  final n = script.length;
  final terminator = switch (blocks) {
    SqlBlocks.none => null,
    SqlBlocks.plsql => _slashLine,
    SqlBlocks.tsql => _goLine,
  };
  final blockStart = switch (blocks) {
    SqlBlocks.none => null,
    SqlBlocks.plsql => _plsqlBlock,
    SqlBlocks.tsql => _tsqlBlock,
  };
  // Inside a block, semicolons don't end the statement; null until the
  // segment's first code decides.
  bool? inBlock;

  void addSegment(int endExclusive, int segmentEnd) {
    final raw = script.substring(segmentStart, endExclusive);
    if (_hasCode(raw)) {
      final leading = raw.length - raw.trimLeft().length;
      statements.add(
        SqlStatement(raw.trim(), segmentStart + leading, segmentEnd),
      );
    }
    inBlock = null;
  }

  while (i < n) {
    final c = script[i];
    final next = i + 1 < n ? script[i + 1] : '';

    if (terminator != null && (i == 0 || script[i - 1] == '\n')) {
      final line = terminator.matchAsPrefix(script, i);
      if (line != null) {
        addSegment(i, line.end);
        i = line.end;
        segmentStart = i;
        continue;
      }
    }
    if (inBlock == null &&
        blockStart != null &&
        c.trim().isNotEmpty &&
        !(c == '-' && next == '-') &&
        !(c == '/' && next == '*')) {
      inBlock = blockStart.matchAsPrefix(script, i) != null;
    }

    if (c == '-' && next == '-') {
      i = _skipLineComment(script, i);
    } else if (c == '/' && next == '*') {
      i = _skipBlockComment(script, i);
    } else if (c == "'") {
      final escapes = i > 0 && (script[i - 1] == 'E' || script[i - 1] == 'e');
      i = _skipQuoted(script, i, "'", backslashEscapes: escapes);
    } else if (c == '"') {
      i = _skipQuoted(script, i, '"', backslashEscapes: false);
    } else if (c == r'$') {
      final tag = _dollarTagAt(script, i);
      if (tag != null) {
        final close = script.indexOf(tag, i + tag.length);
        i = close == -1 ? n : close + tag.length;
      } else {
        i++;
      }
    } else if (c == ';' && inBlock == true) {
      i++;
    } else if (c == ';') {
      addSegment(i, i + 1);
      i++;
      segmentStart = i;
    } else {
      i++;
    }
  }
  addSegment(n, n);
  return statements;
}

/// Returns the statement containing [offset], or the closest one before it
/// when the cursor sits in whitespace between statements.
SqlStatement? statementAt(
  String script,
  int offset, {
  SqlBlocks blocks = SqlBlocks.none,
}) {
  final statements = splitSql(script, blocks: blocks);
  if (statements.isEmpty) return null;
  SqlStatement? candidate;
  for (final s in statements) {
    if (offset < s.start) break;
    candidate = s;
    if (offset <= s.end) return s;
  }
  return candidate ?? statements.first;
}

int _skipLineComment(String s, int i) {
  final end = s.indexOf('\n', i);
  return end == -1 ? s.length : end + 1;
}

int _skipBlockComment(String s, int i) {
  var depth = 0;
  while (i < s.length) {
    if (s.startsWith('/*', i)) {
      depth++;
      i += 2;
    } else if (s.startsWith('*/', i)) {
      depth--;
      i += 2;
      if (depth == 0) return i;
    } else {
      i++;
    }
  }
  return s.length;
}

int _skipQuoted(
  String s,
  int i,
  String quote, {
  required bool backslashEscapes,
}) {
  i++;
  while (i < s.length) {
    final c = s[i];
    if (backslashEscapes && c == r'\') {
      i += 2;
    } else if (c == quote) {
      // A doubled quote is an escaped quote, not the end of the literal.
      if (i + 1 < s.length && s[i + 1] == quote) {
        i += 2;
      } else {
        return i + 1;
      }
    } else {
      i++;
    }
  }
  return s.length;
}

final _dollarTag = RegExp(r'\$([A-Za-z_][A-Za-z0-9_]*)?\$');

String? _dollarTagAt(String s, int i) {
  // `$1` is a parameter placeholder, not a tag; the regex requires a
  // non-digit start so it won't match.
  if (i > 0 && RegExp(r'[A-Za-z0-9_]').hasMatch(s[i - 1])) return null;
  final match = _dollarTag.matchAsPrefix(s, i);
  return match?.group(0);
}

bool _hasCode(String segment) {
  var i = 0;
  while (i < segment.length) {
    final c = segment[i];
    if (c.trim().isEmpty) {
      i++;
    } else if (segment.startsWith('--', i)) {
      i = _skipLineComment(segment, i);
    } else if (segment.startsWith('/*', i)) {
      i = _skipBlockComment(segment, i);
    } else {
      return true;
    }
  }
  return false;
}

/// A parameter placeholder in a statement: `:name`, or `?` (named by its
/// 1-based position among the `?`s run together).
class SqlParam {
  const SqlParam(this.name, this.start, this.end);

  /// `name` for `:name`, `1`, `2`… for `?`.
  final String name;
  final int start;
  final int end;

  bool get positional => int.tryParse(name) != null;
}

final _paramName = RegExp(r'[A-Za-z_][A-Za-z0-9_]*');
final _wordChar = RegExp(r'[A-Za-z0-9_]');

/// The `:name` and `?` placeholders in [sql], outside strings, quoted
/// identifiers, comments and dollar-quoted bodies. Skips `::` casts, `:=`,
/// Oracle trigger `:new.`/`:old.` columns and PostgreSQL's `?|` / `?&`
/// operators. `?` placeholders are numbered from [firstPositional].
List<SqlParam> findSqlParams(String sql, {int firstPositional = 1}) {
  final params = <SqlParam>[];
  var positional = firstPositional;
  var i = 0;
  final n = sql.length;
  while (i < n) {
    final c = sql[i];
    final next = i + 1 < n ? sql[i + 1] : '';
    if (c == '-' && next == '-') {
      i = _skipLineComment(sql, i);
    } else if (c == '/' && next == '*') {
      i = _skipBlockComment(sql, i);
    } else if (c == "'") {
      final escapes = i > 0 && (sql[i - 1] == 'E' || sql[i - 1] == 'e');
      i = _skipQuoted(sql, i, "'", backslashEscapes: escapes);
    } else if (c == '"' || c == '`') {
      i = _skipQuoted(sql, i, c, backslashEscapes: false);
    } else if (c == r'$') {
      final tag = _dollarTagAt(sql, i);
      if (tag != null) {
        final close = sql.indexOf(tag, i + tag.length);
        i = close == -1 ? n : close + tag.length;
      } else {
        i++;
      }
    } else if (c == ':' && next == ':') {
      i += 2;
    } else if (c == ':' && (i == 0 || !_wordChar.hasMatch(sql[i - 1]))) {
      final name = _paramName.matchAsPrefix(sql, i + 1);
      if (name == null || (name.end < n && sql[name.end] == '.')) {
        i = name?.end ?? i + 1;
        continue;
      }
      params.add(SqlParam(name.group(0)!, i, name.end));
      i = name.end;
    } else if (c == '?' && next != '|' && next != '&') {
      params.add(SqlParam('${positional++}', i, i + 1));
      i++;
    } else {
      i++;
    }
  }
  return params;
}

/// [sql] with each of its [params] replaced by its value in [values],
/// as typed (a SQL expression such as `'text'`, `42` or `now()`); a blank
/// value becomes NULL.
String bindSqlParams(
  String sql,
  List<SqlParam> params,
  Map<String, String> values,
) {
  final out = StringBuffer();
  var last = 0;
  for (final p in params) {
    final value = values[p.name]?.trim() ?? '';
    out
      ..write(sql.substring(last, p.start))
      ..write(value.isEmpty ? 'NULL' : value);
    last = p.end;
  }
  return (out..write(sql.substring(last))).toString();
}

/// Whether [sql] only reads, so running it again (e.g. to export every row)
/// changes nothing. Conservative: it must start with a reading keyword and
/// mention no writing one outside strings and comments, so a query that
/// merely names a column `update` is refused too.
bool isReadOnlyQuery(String sql) {
  final code = sql
      .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), ' ')
      .replaceAll(RegExp(r'--[^\n]*'), ' ')
      .replaceAll(RegExp(r"'(?:[^']|'')*'"), "''")
      .toLowerCase();
  final first = RegExp(r'^[\s(]*([a-z]+)').firstMatch(code)?.group(1);
  const reading = {'select', 'with', 'values', 'table', 'show', 'explain'};
  if (!reading.contains(first)) return false;
  return !RegExp(
    r'\b(insert|update|delete|merge|upsert|replace|into|truncate|drop|alter|'
    r'create|grant|revoke|call|exec|execute|do|copy|analyze|lock|set)\b',
  ).hasMatch(code);
}

const _identPart =
    r'(?:"(?:[^"]|"")+"|`(?:[^`]|``)+`|\[(?:[^\]]|\]\])+\]|'
    r'[\p{L}_][\p{L}\p{N}_$#]*)';

/// The table a plain single-table `SELECT … FROM [schema.]table` reads, as
/// its name segments without quotes; null for joins, unions, subqueries and
/// other statements, where the rows don't come from one table.
List<({String name, bool quoted})>? selectSourceTable(String sql) {
  final code = sql
      .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), ' ')
      .replaceAll(RegExp(r'--[^\n]*'), ' ')
      .replaceAll(RegExp(r"'(?:[^']|'')*'"), "''")
      .trim();
  final lower = code.toLowerCase();
  if (!lower.startsWith(RegExp(r'select\b')) ||
      RegExp(r'\bselect\b').allMatches(lower).length != 1 ||
      RegExp(r'\bfrom\b').allMatches(lower).length != 1 ||
      RegExp(r'\b(join|union|intersect|except|minus|apply)\b')
          .hasMatch(lower)) {
    return null;
  }
  final from = RegExp(
    '\\bfrom\\s+($_identPart(?:\\s*\\.\\s*$_identPart)*)',
    caseSensitive: false,
    unicode: true,
  ).firstMatch(code);
  if (from == null) return null;
  // `FROM a x, b y` reads two tables.
  final rest = code.substring(from.end);
  if (RegExp(
    r'^(?:\s+(?:as\s+)?[\p{L}_][\p{L}\p{N}_$#]*)?\s*[,(]',
    caseSensitive: false,
    unicode: true,
  ).hasMatch(rest)) {
    return null;
  }
  return [
    for (final m in RegExp(
      _identPart,
      unicode: true,
    ).allMatches(from.group(1)!))
      switch (m[0]!) {
        final p when p.startsWith('"') || p.startsWith('`') => (
          name: p.substring(1, p.length - 1).replaceAll(p[0] * 2, p[0]),
          quoted: true,
        ),
        final p when p.startsWith('[') => (
          name: p.substring(1, p.length - 1).replaceAll(']]', ']'),
          quoted: true,
        ),
        final p => (name: p, quoted: false),
      },
  ];
}

/// How scripts for [engine] are split into statements.
SqlBlocks sqlBlocksFor(DatabaseEngine? engine) => switch (engine) {
  DatabaseEngine.oracle => SqlBlocks.plsql,
  DatabaseEngine.sqlserver => SqlBlocks.tsql,
  _ => SqlBlocks.none,
};
