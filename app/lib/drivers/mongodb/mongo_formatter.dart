/// Pretty-prints the JSON-like documents in MongoDB shell code for the
/// editor's Format action.
///
/// Objects and arrays holding objects or arrays are expanded one entry per
/// line; arrays of plain values and empty `{}` / `[]` stay on one line.
/// Code outside any object or array (`db.users.find(`), including the
/// bodies of loops and functions, is kept as written, as are strings,
/// regular expressions and comments.
library;

/// Formats [source] with [indent] spaces per level.
String formatMongoShell(String source, {int indent = 2}) =>
    _MongoFormatter(source, ' ' * indent).run();

/// What the pre-pass learns about an opening bracket.
class _Bracket {
  _Bracket(this.char);

  final String char;

  /// Index of the closing bracket; null when it's never closed.
  int? close;

  /// Holds code, not just whitespace and comments.
  bool content = false;

  /// Holds an object, array or comment, at any depth.
  bool nested = false;
}

class _MongoFormatter {
  _MongoFormatter(this.s, this.unit);

  final String s;
  final String unit;
  final out = StringBuffer();
  var i = 0;

  late final Map<int, _Bracket> brackets = _scanBrackets();

  /// Open brackets: `{`, `[` (expanded), `<` (an array kept on one line)
  /// or `(` (a call inside a document).
  final stack = <String>[];

  /// Expanded `{` and `[` in [stack].
  var depth = 0;

  /// Indent of the line the outermost open document started on.
  var base = '';

  /// Last character written that wasn't whitespace, for telling a regex
  /// from a division and a document from a code block.
  var last = '';

  /// Last character written.
  var tail = '';

  /// A line break (and indent) is due before the next output. Written
  /// lazily, so a break that's followed by another needs no taking back.
  var pendingBreak = false;

  /// Leading whitespace of the output line being written.
  var lineIndent = '';
  var lineHasText = false;

  bool get inDocument => stack.isNotEmpty;
  bool get expanded =>
      stack.isNotEmpty && (stack.last == '{' || stack.last == '[');

  String run() {
    while (i < s.length) {
      _step();
    }
    return out.toString().trimRight().replaceAll(RegExp(r'[ \t]+\n'), '\n');
  }

  void _newline() => pendingBreak = true;

  void _emit(String text) {
    if (pendingBreak) {
      pendingBreak = false;
      final indent = base + unit * depth;
      out
        ..write('\n')
        ..write(indent);
      lineIndent = indent;
      lineHasText = false;
      tail = '\n';
    }
    if (text.isEmpty) return;
    out.write(text);
    for (var k = 0; k < text.length; k++) {
      final c = text[k];
      if (c == '\n') {
        lineIndent = '';
        lineHasText = false;
      } else if (c == ' ' || c == '\t') {
        if (!lineHasText) lineIndent += c;
      } else {
        lineHasText = true;
        last = c;
      }
    }
    tail = text[text.length - 1];
  }

  void _step() {
    final ch = s[i];

    if (ch == '"' || ch == "'" || ch == '`') {
      final start = i;
      i = _quotedEnd(i);
      _emit(s.substring(start, i));
      return;
    }
    if (s.startsWith('//', i)) {
      final nl = s.indexOf('\n', i);
      final end = nl < 0 ? s.length : nl;
      if (inDocument && !pendingBreak && tail != ' ' && tail != '\n') {
        _emit(' ');
      }
      _emit(s.substring(i, end));
      i = end;
      if (inDocument) {
        _newline();
        _skipSpace();
      }
      return;
    }
    if (s.startsWith('/*', i)) {
      final close = s.indexOf('*/', i + 2);
      final end = close < 0 ? s.length : close + 2;
      _emit(s.substring(i, end));
      i = end;
      return;
    }
    if (ch == '/' && _regexCanStart(last)) {
      final start = i;
      i = _regexEnd(i);
      _emit(s.substring(start, i));
      return;
    }

    if (!inDocument) {
      // A document is an argument or value; other braces are code blocks
      // (`for (…) {`, `=> {`) and stay as written.
      if ((ch == '{' || ch == '[') && '(,=:['.contains(last) && last != '') {
        base = lineIndent;
        _open(ch);
      } else {
        _emit(ch);
        i++;
      }
      return;
    }

    // Inside a document whitespace is rewritten: dropped next to
    // punctuation, one space elsewhere (`new Date`, `a - -b`).
    if (ch.trim().isEmpty) {
      _skipSpace();
      final needsSpace =
          !pendingBreak &&
          i < s.length &&
          tail != ' ' &&
          tail != '\n' &&
          !'{[(,:'.contains(tail) &&
          !'}]),:;'.contains(s[i]);
      if (needsSpace) _emit(' ');
      return;
    }

    switch (ch) {
      case '{' || '[':
        _open(ch);
      case '}' || ']':
        final open = stack.isEmpty ? null : stack.removeLast();
        if (open == '{' || open == '[') {
          depth--;
          _newline();
        }
        _emit(ch);
        i++;
      case '(':
        stack.add('(');
        _emit(ch);
        i++;
      case ')':
        if (stack.isNotEmpty) stack.removeLast();
        _emit(ch);
        i++;
      case ',':
        _emit(',');
        i++;
        // A comment after the comma stays on its line; it ends the line.
        var j = i;
        while (j < s.length && (s[j] == ' ' || s[j] == '\t')) {
          j++;
        }
        if (expanded && s.startsWith('//', j)) {
          i = j;
          return;
        }
        if (expanded) {
          _newline();
        } else {
          _emit(' ');
        }
        _skipSpace();
      case ':':
        _emit(': ');
        i++;
        _skipSpace();
      default:
        _emit(ch);
        i++;
    }
  }

  void _open(String ch) {
    final info = brackets[i];
    final close = info?.close;
    if (close != null && !info!.content && !info.nested) {
      _emit(ch == '{' ? '{}' : '[]');
      i = close + 1;
      return;
    }
    i++;
    if (ch == '[' && close != null && !info!.nested) {
      stack.add('<');
      _emit('[');
      _skipSpace();
      return;
    }
    // The bracket goes at the outer level, so write a due break first.
    _emit('');
    stack.add(ch);
    depth++;
    _emit(ch);
    _newline();
    _skipSpace();
  }

  void _skipSpace() {
    while (i < s.length && s[i].trim().isEmpty) {
      i++;
    }
  }

  /// One pass over [s] pairing brackets, skipping strings, regexes and
  /// comments.
  Map<int, _Bracket> _scanBrackets() {
    final result = <int, _Bracket>{};
    final open = <_Bracket>[];
    var prev = '';
    var j = 0;
    while (j < s.length) {
      final ch = s[j];
      if (ch == '"' || ch == "'" || ch == '`') {
        if (open.isNotEmpty) open.last.content = true;
        j = _quotedEnd(j);
        prev = ch;
        continue;
      }
      if (s.startsWith('//', j) || s.startsWith('/*', j)) {
        if (open.isNotEmpty) open.last.nested = true;
        if (s.startsWith('//', j)) {
          final nl = s.indexOf('\n', j);
          j = nl < 0 ? s.length : nl;
        } else {
          final close = s.indexOf('*/', j + 2);
          j = close < 0 ? s.length : close + 2;
        }
        continue;
      }
      if (ch == '/' && _regexCanStart(prev)) {
        if (open.isNotEmpty) open.last.content = true;
        j = _regexEnd(j);
        prev = '/';
        continue;
      }
      if ('{[('.contains(ch)) {
        if (open.isNotEmpty) {
          open.last.content = true;
          if (ch != '(') open.last.nested = true;
        }
        final bracket = _Bracket(ch);
        result[j] = bracket;
        open.add(bracket);
      } else if ('}])'.contains(ch)) {
        if (open.isNotEmpty) {
          final closed = open.removeLast()..close = j;
          if (closed.nested && open.isNotEmpty) open.last.nested = true;
        }
      } else if (ch.trim().isNotEmpty && open.isNotEmpty) {
        open.last.content = true;
      }
      if (ch.trim().isNotEmpty) prev = ch;
      j++;
    }
    return result;
  }

  static bool _regexCanStart(String before) =>
      before.isEmpty || '(,:[{=!&|?;'.contains(before);

  /// End of the quoted string starting at [from], escapes included.
  int _quotedEnd(int from) {
    final q = s[from];
    var j = from + 1;
    while (j < s.length && s[j] != q) {
      if (s[j] == r'\') j++;
      j++;
    }
    return (j + 1).clamp(0, s.length);
  }

  /// End of the /regex/flags literal starting at [from].
  int _regexEnd(int from) {
    var j = from + 1;
    var inClass = false;
    while (j < s.length && s[j] != '\n') {
      final c = s[j];
      if (c == r'\') {
        j += 2;
        continue;
      }
      if (c == '[') inClass = true;
      if (c == ']') inClass = false;
      if (c == '/' && !inClass) break;
      j++;
    }
    j = (j + 1).clamp(0, s.length);
    while (j < s.length && RegExp('[a-z]').hasMatch(s[j])) {
      j++;
    }
    return j;
  }
}
