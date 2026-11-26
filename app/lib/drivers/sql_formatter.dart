/// Pretty-prints SQL for the editor's Format action.
///
/// Each clause keyword (SELECT, FROM, WHERE, ...) starts a line with its
/// contents indented below it, list items and WHERE conditions go one per
/// line, and subqueries are indented. Strings, quoted identifiers and
/// comments are kept verbatim, and keywords are uppercased.
library;

enum _Kind { word, quoted, string, number, comment, lineComment, punct, op }

class _Token {
  _Token(this.kind, this.text, this.spaceBefore, {this.ownLine = false});

  final _Kind kind;
  final String text;

  /// The source had whitespace (or a comment) before this token.
  final bool spaceBefore;

  /// Only whitespace is before this token on its source line.
  final bool ownLine;

  String get upper => text.toUpperCase();
  bool get isWord => kind == _Kind.word;
  bool get isComment => kind == _Kind.comment || kind == _Kind.lineComment;
}

const _keywords = {
  'ADD', 'ALL', 'ALTER', 'AND', 'ANY', 'AS', 'ASC', 'BEGIN', 'BETWEEN', //
  'BY', 'CASCADE', 'CASE', 'CAST', 'COMMIT', 'CONFLICT', 'CONSTRAINT', //
  'CREATE', 'CROSS', 'DEFAULT', 'DELETE', 'DESC', 'DISTINCT', 'DROP', //
  'ELSE', 'END', 'IF', //
  'EXCEPT', 'EXISTS', 'FALSE', 'FETCH', 'FILTER', 'FOREIGN', 'FROM', //
  'FULL', 'GRANT', 'GROUP', 'HAVING', 'ILIKE', 'IN', 'INNER', 'INSERT', //
  'INTERSECT', 'INTO', 'IS', 'JOIN', 'LATERAL', 'LEFT', 'LIKE', 'LIMIT', //
  'NATURAL', 'NOT', 'NOTHING', 'NULL', 'OFFSET', 'ON', 'OR', 'ORDER', //
  'OUTER', 'OVER', 'PARTITION', 'PRIMARY', 'RECURSIVE', 'REFERENCES', //
  'RESTRICT', 'RETURNING', 'REVOKE', 'RIGHT', 'ROLLBACK', 'SELECT', 'SET', //
  'SOME', 'TABLE', 'THEN', 'TRUE', 'TRUNCATE', 'UNION', 'UNIQUE', //
  'UPDATE', 'USING', 'VALUES', 'WHEN', 'WHERE', 'WINDOW', 'WITH',
};

/// Keywords that start a clause whose contents go on the following lines.
const _blockClauses = {
  'SELECT', 'FROM', 'WHERE', 'GROUP BY', 'ORDER BY', 'HAVING', 'SET', //
  'VALUES', 'RETURNING', 'WINDOW',
};

/// Keywords that start a line but keep their contents beside them.
const _lineClauses = {'LIMIT', 'OFFSET', 'FETCH'};

/// Clauses whose top-level commas separate items, one per line.
const _listClauses = {
  'SELECT', 'GROUP BY', 'ORDER BY', 'SET', 'VALUES', 'RETURNING', 'WITH', //
  'FROM',
};

const _joinStarts = {
  'JOIN', 'LEFT', 'RIGHT', 'FULL', 'INNER', 'CROSS', //
  'NATURAL',
};

/// Formats [sql]. [backslashEscapes] is for engines (MySQL, ClickHouse)
/// where a backslash escapes the next character in a string literal;
/// [hashComments] for MySQL, where `#` starts a line comment.
String formatSql(
  String sql, {
  bool backslashEscapes = false,
  bool hashComments = false,
}) {
  final tokens = _tokenize(sql, backslashEscapes, hashComments);
  if (tokens.isEmpty) return sql.trim();
  return _Formatter(tokens).run();
}

List<_Token> _tokenize(String s, bool backslashEscapes, bool hashComments) {
  final tokens = <_Token>[];
  final n = s.length;
  var i = 0;
  var space = false;

  bool isWordStart(int c) =>
      (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c > 127;
  bool isWordPart(int c) => isWordStart(c) || (c >= 48 && c <= 57) || c == 36;
  bool isDigit(int c) => c >= 48 && c <= 57;

  /// End of a quoted run opened at [start] by [q].
  int quoted(int start, String q, {bool escapes = false}) {
    var j = start + 1;
    while (j < n) {
      final ch = s[j];
      if (escapes && ch == r'\') {
        j += 2;
        continue;
      }
      if (ch == q) {
        if (j + 1 < n && s[j + 1] == q) {
          j += 2;
          continue;
        }
        return j + 1;
      }
      j++;
    }
    return n;
  }

  void add(_Kind kind, int start, int end) {
    var j = start - 1;
    while (j >= 0 && (s[j] == ' ' || s[j] == '\t')) {
      j--;
    }
    tokens.add(
      _Token(
        kind,
        s.substring(start, end),
        space,
        ownLine: j < 0 || s[j] == '\n',
      ),
    );
    space = false;
    i = end;
  }

  while (i < n) {
    final c = s.codeUnitAt(i);
    final ch = s[i];
    if (ch.trim().isEmpty) {
      space = true;
      i++;
    } else if ((ch == '-' && i + 1 < n && s[i + 1] == '-') ||
        (hashComments && ch == '#')) {
      final nl = s.indexOf('\n', i);
      add(_Kind.lineComment, i, nl < 0 ? n : nl);
      space = true;
    } else if (ch == '/' && i + 1 < n && s[i + 1] == '*') {
      var depth = 0;
      var j = i;
      while (j < n) {
        if (s.startsWith('/*', j)) {
          depth++;
          j += 2;
        } else if (s.startsWith('*/', j)) {
          depth--;
          j += 2;
          if (depth == 0) break;
        } else {
          j++;
        }
      }
      add(_Kind.comment, i, j);
      space = true;
    } else if (ch == "'") {
      final escapes =
          backslashEscapes ||
          (tokens.isNotEmpty &&
              !space &&
              tokens.last.isWord &&
              tokens.last.upper == 'E');
      if (escapes && !backslashEscapes) {
        // Merge the E prefix into the string.
        final prefix = tokens.removeLast();
        space = prefix.spaceBefore;
        add(_Kind.string, i - 1, quoted(i, "'", escapes: true));
      } else {
        add(_Kind.string, i, quoted(i, "'", escapes: escapes));
      }
    } else if (ch == '"' || ch == '`') {
      add(_Kind.quoted, i, quoted(i, ch, escapes: backslashEscapes));
    } else if (ch == r'$') {
      final m = RegExp(r'\$([A-Za-z_][A-Za-z0-9_]*)?\$').matchAsPrefix(s, i);
      if (m != null) {
        final tag = m[0]!;
        final close = s.indexOf(tag, m.end);
        add(_Kind.string, i, close < 0 ? n : close + tag.length);
      } else {
        // $1 placeholders.
        var j = i + 1;
        while (j < n && isDigit(s.codeUnitAt(j))) {
          j++;
        }
        add(_Kind.word, i, j == i + 1 ? i + 1 : j);
      }
    } else if (isDigit(c) ||
        (ch == '.' && i + 1 < n && isDigit(s.codeUnitAt(i + 1)))) {
      final m = RegExp(r'(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?')
          .matchAsPrefix(s, i)!;
      add(_Kind.number, i, m.end);
    } else if (isWordStart(c)) {
      var j = i + 1;
      while (j < n && isWordPart(s.codeUnitAt(j))) {
        j++;
      }
      add(_Kind.word, i, j);
    } else if ('(),;.[]'.contains(ch)) {
      add(_Kind.punct, i, i + 1);
    } else {
      var j = i + 1;
      while (j < n &&
          '<>=!~+-*/%^&|#@:?'.contains(s[j]) &&
          !s.startsWith('--', j) &&
          !(hashComments && s[j] == '#') &&
          !s.startsWith('/*', j)) {
        j++;
      }
      add(_Kind.op, i, j);
    }
  }
  return tokens;
}

/// A level of query nesting: the whole statement or a subquery.
class _Scope {
  _Scope(this.base);

  /// Indent of this scope's clause keywords.
  final int base;
  String? clause;
  bool sawUpdate = false;
  bool between = false;

  /// Open parentheses inside this scope that are kept on one line.
  int inlineParens = 0;
}

enum _ParenKind { inline, subquery, block }

class _Formatter {
  _Formatter(this.tokens);

  final List<_Token> tokens;
  final out = StringBuffer();
  final scopes = <_Scope>[_Scope(0)];
  final parens = <(_ParenKind, int)>[];

  /// Indent of the line being written.
  var lineIndent = 0;

  /// Nothing is written on the current line yet. Line breaks and the
  /// indent are written lazily, with the line's first token, so nothing
  /// written ever needs taking back.
  var atLineStart = true;

  /// Line breaks to write before the next token: 1, or 2 between
  /// statements.
  var pendingBreaks = 0;
  _Token? prev;

  /// The statement started with CREATE ... TABLE and hasn't opened its
  /// column list yet.
  var createTable = false;

  /// First word of the current statement.
  String? firstWord;

  _Scope get scope => scopes.last;

  String run() {
    for (var i = 0; i < tokens.length; i++) {
      _token(i);
    }
    return out.isEmpty ? '' : '$out\n';
  }

  _Token? _next(int i) {
    for (var j = i + 1; j < tokens.length; j++) {
      if (!tokens[j].isComment) return tokens[j];
    }
    return null;
  }

  void _newline(int indent) {
    if (!atLineStart) {
      atLineStart = true;
      pendingBreaks = 1;
    }
    lineIndent = indent;
  }

  void _write(String text, {required bool space}) {
    if (atLineStart) {
      if (out.isNotEmpty) out.write('\n' * pendingBreaks);
      out.write('  ' * lineIndent);
      atLineStart = false;
      pendingBreaks = 0;
    } else if (space) {
      out.write(' ');
    }
    out.write(text);
  }

  bool _inlineDepth() => scope.inlineParens > 0;

  void _token(int i) {
    final t = tokens[i];
    final p = prev;
    final next = _next(i);

    if (t.isComment) {
      // A comment that ended a source line goes back onto the line it
      // followed, not the one a comma or clause just started.
      if (!t.ownLine && atLineStart && out.isNotEmpty) {
        // The pending line break stays, now after the comment.
        out.write(' ${t.text}');
        return;
      }
      if (t.ownLine && !atLineStart) _newline(lineIndent);
      _write(t.text, space: true);
      if (t.kind == _Kind.lineComment) _newline(lineIndent);
      return;
    }
    prev = t;

    // Default spacing: one space where the source had any, none around
    // dots, after an opening and before a closing parenthesis or comma.
    var space = t.spaceBefore;
    if (t.text == ',' || t.text == ')' || t.text == '.' || t.text == ']') {
      space = false;
    }
    if (t.text == ';') space = false;
    if (p != null && (p.text == '(' || p.text == '.' || p.text == '[')) {
      space = false;
    }
    if (p?.text == ',') space = true;

    if (t.isWord) {
      _word(i, t, p, next, space);
      return;
    }

    switch (t.text) {
      case '(':
        final subquery =
            next != null &&
            next.isWord &&
            (next.upper == 'SELECT' || next.upper == 'WITH');
        if (subquery) {
          _write('(', space: space);
          parens.add((_ParenKind.subquery, lineIndent));
          scopes.add(_Scope(lineIndent + 1));
        } else if (createTable && !_inlineDepth() && scopes.length == 1) {
          createTable = false;
          _write('(', space: space);
          parens.add((_ParenKind.block, lineIndent));
          scope.clause = 'CREATE TABLE';
          _newline(lineIndent + 1);
        } else {
          _write('(', space: space);
          parens.add((_ParenKind.inline, lineIndent));
          scope.inlineParens++;
        }
      case ')':
        if (parens.isEmpty) {
          _write(')', space: space);
          return;
        }
        final (kind, indent) = parens.removeLast();
        switch (kind) {
          case _ParenKind.subquery:
            if (scopes.length > 1) scopes.removeLast();
            _newline(indent);
          case _ParenKind.block:
            scope.clause = null;
            _newline(indent);
          case _ParenKind.inline:
            if (scope.inlineParens > 0) scope.inlineParens--;
        }
        _write(')', space: space);
      case ',':
        _write(',', space: false);
        if (_inlineDepth()) return;
        final clause = scope.clause;
        if (clause == 'WITH') {
          _newline(scope.base);
        } else if (clause == 'CREATE TABLE') {
          _newline(lineIndent);
        } else if (_listClauses.contains(clause)) {
          _newline(scope.base + 1);
        }
      case ';':
        _write(';', space: false);
        scopes
          ..clear()
          ..add(_Scope(0));
        parens.clear();
        createTable = false;
        atLineStart = true;
        pendingBreaks = 2;
        lineIndent = 0;
        prev = null;
      default:
        _write(t.text, space: space);
    }
  }

  void _word(int i, _Token t, _Token? p, _Token? next, bool space) {
    final upper = t.upper;
    final pUpper = p != null && p.isWord ? p.upper : null;
    final nUpper = next != null && next.isWord ? next.upper : null;

    // Words beside a dot or called like functions are names.
    final isName =
        p?.text == '.' ||
        next?.text == '.' ||
        (next?.text == '(' &&
            !next!.spaceBefore &&
            !const {
              'IN', 'EXISTS', 'VALUES', 'AS', 'ON', 'USING', 'OVER', //
              'FILTER', 'ANY', 'ALL', 'SOME', 'NOT', 'AND', 'OR', 'CAST',
            }.contains(upper));
    final keyword =
        !isName &&
        (_keywords.contains(upper) ||
            (upper == 'KEY' && (pUpper == 'PRIMARY' || pUpper == 'FOREIGN')));
    final text = keyword ? upper : t.text;

    if (p == null) firstWord = upper;
    if (keyword && upper == 'TABLE' && firstWord == 'CREATE') {
      createTable = true;
    }
    // CREATE TABLE ... AS SELECT has no column list.
    if (keyword && upper == 'AS') createTable = false;

    if (!keyword || _inlineDepth()) {
      _write(text, space: space);
      return;
    }

    // The AND of BETWEEN x AND y, whatever the clause.
    if (upper == 'AND' && scope.between) {
      scope.between = false;
      _write(text, space: space);
      return;
    }

    // Two-word clauses: GROUP BY, ORDER BY.
    var clause = upper;
    if ((upper == 'GROUP' || upper == 'ORDER') && nUpper == 'BY') {
      clause = '$upper BY';
    }
    if (upper == 'BY' && (pUpper == 'GROUP' || pUpper == 'ORDER')) {
      _write(text, space: true);
      _newline(scope.base + 1);
      return;
    }

    if (upper == 'UPDATE' && !const {'DO', 'FOR', 'ON'}.contains(pUpper)) {
      scope.sawUpdate = true;
    }

    final startsBlock =
        _blockClauses.contains(clause) &&
        !(upper == 'FROM' && const {'DELETE', 'DISTINCT'}.contains(pUpper)) &&
        !(upper == 'SET' && !scope.sawUpdate) &&
        !(upper == 'SET' && const {'DELETE', 'UPDATE'}.contains(pUpper));

    if (startsBlock) {
      scope.clause = clause;
      if (p != null) _newline(scope.base);
      _write(text, space: space);
      if (clause == 'GROUP BY' || clause == 'ORDER BY') return; // BY next.
      // SELECT DISTINCT stays together.
      if (upper == 'SELECT' && (nUpper == 'DISTINCT' || nUpper == 'ALL')) {
        return;
      }
      _newline(scope.base + 1);
      return;
    }

    if (upper == 'DISTINCT' || upper == 'ALL') {
      if (pUpper == 'SELECT') {
        _write(text, space: true);
        if (!(upper == 'DISTINCT' && nUpper == 'ON')) _newline(scope.base + 1);
        return;
      }
    }

    if (_lineClauses.contains(upper) ||
        const {'UNION', 'INTERSECT', 'EXCEPT'}.contains(upper)) {
      scope.clause = upper;
      if (p != null) _newline(scope.base);
      _write(text, space: space);
      return;
    }

    if (upper == 'WITH' && p == null) {
      scope.clause = 'WITH';
      _write(text, space: space);
      return;
    }

    // A statement after a WITH clause's last CTE.
    if (const {'INSERT', 'UPDATE', 'DELETE'}.contains(upper) &&
        p?.text == ')') {
      scope.clause = upper;
      _newline(scope.base);
      _write(text, space: space);
      return;
    }

    if (_joinStarts.contains(upper) &&
        !const {
          'LEFT', 'RIGHT', 'FULL', 'INNER', 'CROSS', 'NATURAL', //
          'OUTER',
        }.contains(pUpper) &&
        (upper == 'JOIN' || _joinFollows(i))) {
      scope.clause = 'JOIN';
      _newline(scope.base + 1);
      _write(text, space: space);
      return;
    }

    if ((upper == 'AND' || upper == 'OR') &&
        (scope.clause == 'WHERE' || scope.clause == 'HAVING')) {
      _newline(scope.base + 1);
      _write(text, space: space);
      return;
    }

    if (upper == 'BETWEEN') scope.between = true;
    _write(text, space: space);
  }

  /// LEFT / RIGHT / ... begin a join when JOIN follows within a couple of
  /// words (LEFT OUTER JOIN, NATURAL LEFT JOIN).
  bool _joinFollows(int i) {
    var seen = 0;
    for (var j = i + 1; j < tokens.length && seen < 3; j++) {
      final t = tokens[j];
      if (t.isComment) continue;
      if (!t.isWord) return false;
      if (t.upper == 'JOIN') return true;
      seen++;
    }
    return false;
  }
}
