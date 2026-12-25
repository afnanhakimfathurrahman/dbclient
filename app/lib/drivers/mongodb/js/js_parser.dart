/// Parser for the JavaScript the MongoDB editor runs: ES2020 statements and
/// expressions without classes, generators or modules. [parseJs] reads a
/// script into a [JsProgram]; semicolons are optional, as in mongosh.
///
/// mongosh's `use <db>` and `show <what>` lines are read as calls:
/// `use('db')`, `show('what')`.
library;

import 'js_ast.dart';

/// Parses [source]. Throws [FormatException] with the line and column of
/// the first syntax error.
JsProgram parseJs(String source) {
  final parser = _Parser(source, _Lexer(source, 0, source.length).tokens());
  final body = <JsStatement>[];
  while (!parser.atEnd) {
    body.add(parser.statement());
  }
  return JsProgram(source, body);
}

/// Line and column of [offset] in [source], 1-based, as `line L, column C`.
String jsPosition(String source, int offset) {
  final before = source.substring(0, offset.clamp(0, source.length));
  final line = '\n'.allMatches(before).length + 1;
  final column = offset - (before.lastIndexOf('\n') + 1) + 1;
  return 'line $line, column $column';
}

enum _T { name, number, string, template, regex, punct, eof }

class _Token {
  _Token(this.type, this.value, this.start, this.end, this.newlineBefore);

  final _T type;

  /// The text for names and punctuators, the value for literals, a
  /// [_TemplateParts] for templates and a (pattern, flags) record for
  /// regexes.
  final Object? value;
  final int start;
  final int end;

  /// A line break separates this token from the previous one.
  final bool newlineBefore;

  bool isPunct(String p) => type == _T.punct && value == p;
  bool isName(String n) => type == _T.name && value == n;

  @override
  String toString() => switch (type) {
    _T.eof => 'end of script',
    _T.string => 'string',
    _T.number => 'number',
    _T.template => 'template',
    _T.regex => 'regular expression',
    _ => '"$value"',
  };
}

/// A template's text parts and the source ranges of its `${…}` parts.
class _TemplateParts {
  _TemplateParts(this.quasis, this.expressions);

  final List<String> quasis;
  final List<(int, int)> expressions;
}

const _punctuators = [
  '>>>=', '...', '===', '!==', '**=', '<<=', '>>=', '>>>', '&&=', '||=', //
  '??=', '=>', '==', '!=', '<=', '>=', '&&', '||', '??', '?.', '++', '--', //
  '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^=', '**', '<<', '>>', //
  '{', '}', '(', ')', '[', ']', ';', ',', '<', '>', '+', '-', '*', '/', //
  '%', '&', '|', '^', '!', '~', '?', ':', '=', '.', //
];

/// Keywords after which `/` starts a regex rather than dividing.
const _beforeRegex = {
  'return', 'typeof', 'instanceof', 'in', 'of', 'new', 'delete', 'void', //
  'throw', 'case', 'do', 'else', 'await', 'yield', //
};

final _identStart = RegExp(r'[A-Za-z_$\u00C0-\uFFFF]');
final _identPart = RegExp(r'[A-Za-z0-9_$\u00C0-\uFFFF]');

class _Lexer {
  _Lexer(this.source, this.pos, this.end);

  final String source;
  int pos;
  final int end;

  Never fail(String message, [int? at]) =>
      throw FormatException('$message (${jsPosition(source, at ?? pos)})');

  List<_Token> tokens() {
    final out = <_Token>[];
    while (true) {
      final newline = _skipSpace();
      if (pos >= end) {
        out.add(_Token(_T.eof, null, end, end, true));
        return out;
      }
      out.add(_next(newline, out.lastOrNull));
    }
  }

  /// Skips spaces and comments; true if they include a line break.
  bool _skipSpace() {
    var newline = false;
    while (pos < end) {
      final c = source[pos];
      if (c == '\n' || c == '\r' || c == '\u2028' || c == '\u2029') {
        newline = true;
        pos++;
      } else if (c.trim().isEmpty) {
        pos++;
      } else if (source.startsWith('//', pos)) {
        final eol = source.indexOf('\n', pos);
        pos = eol < 0 || eol > end ? end : eol;
      } else if (source.startsWith('/*', pos)) {
        final close = source.indexOf('*/', pos + 2);
        if (close < 0 || close + 2 > end) fail('Unclosed comment');
        if (source.substring(pos, close).contains('\n')) newline = true;
        pos = close + 2;
      } else {
        break;
      }
    }
    return newline;
  }

  _Token _next(bool newline, _Token? previous) {
    final start = pos;
    final c = source[pos];
    _Token token(_T type, Object? value) =>
        _Token(type, value, start, pos, newline);

    if (_identStart.hasMatch(c)) {
      pos++;
      while (pos < end && _identPart.hasMatch(source[pos])) {
        pos++;
      }
      return token(_T.name, source.substring(start, pos));
    }
    if (_isDigit(c) ||
        (c == '.' && pos + 1 < end && _isDigit(source[pos + 1]))) {
      return token(_T.number, _number());
    }
    if (c == '"' || c == "'") return token(_T.string, _string(c));
    if (c == '`') return token(_T.template, _template());
    if (c == '/' && _regexAllowed(previous)) {
      return token(_T.regex, _regex());
    }
    for (final p in _punctuators) {
      if (source.startsWith(p, pos) && pos + p.length <= end) {
        // `a?.5:b` is a conditional, not optional chaining.
        if (p == '?.' && pos + 2 < end && _isDigit(source[pos + 2])) continue;
        pos += p.length;
        return token(_T.punct, p);
      }
    }
    fail('Unexpected character "$c"');
  }

  static bool _isDigit(String c) {
    final unit = c.codeUnitAt(0);
    return unit >= 0x30 && unit <= 0x39;
  }

  bool _regexAllowed(_Token? previous) => switch (previous) {
    null => true,
    _Token(type: _T.punct, :final value) => !const {
      ')',
      ']',
      '}',
    }.contains(value),
    _Token(type: _T.name, :final value) => _beforeRegex.contains(value),
    _ => false,
  };

  num _number() {
    final prefixed = RegExp(r'0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+')
        .matchAsPrefix(source, pos);
    if (prefixed != null) {
      pos = prefixed.end;
      final text = prefixed.group(0)!.replaceAll('_', '');
      final radix = switch (text[1]) {
        'x' || 'X' => 16,
        'b' || 'B' => 2,
        _ => 8,
      };
      _noIdentifierAfter();
      return _int(BigInt.parse(text.substring(2), radix: radix));
    }
    final match = RegExp(r'(\d[\d_]*\.?[\d_]*|\.\d[\d_]*)([eE][-+]?\d+)?')
        .matchAsPrefix(source, pos)!;
    pos = match.end;
    if (pos < end && source[pos] == 'n') fail('BigInt is not supported');
    _noIdentifierAfter();
    final text = match.group(0)!.replaceAll('_', '');
    if (!text.contains(RegExp('[.eE]'))) return _int(BigInt.parse(text));
    final value = double.parse(text);
    if (value.isFinite &&
        value == value.truncateToDouble() &&
        value.abs() <= 9007199254740991) {
      return value.toInt();
    }
    return value;
  }

  /// Integers stay ints while exact, as JavaScript numbers are.
  static num _int(BigInt value) =>
      value.bitLength <= 53 ? value.toInt() : value.toDouble();

  void _noIdentifierAfter() {
    if (pos < end && _identStart.hasMatch(source[pos])) {
      fail('Invalid number');
    }
  }

  String _string(String quote) {
    pos++;
    final out = StringBuffer();
    while (true) {
      if (pos >= end || source[pos] == '\n') fail('Unclosed string');
      final c = source[pos++];
      if (c == quote) return out.toString();
      if (c == r'\') {
        _escape(out);
      } else {
        out.write(c);
      }
    }
  }

  void _escape(StringBuffer out) {
    if (pos >= end) fail('Unclosed string');
    final e = source[pos++];
    switch (e) {
      case 'n':
        out.write('\n');
      case 't':
        out.write('\t');
      case 'r':
        out.write('\r');
      case 'b':
        out.write('\b');
      case 'f':
        out.write('\f');
      case 'v':
        out.write('\v');
      case '0' when pos >= end || !_isDigit(source[pos]):
        out.write('\x00');
      case 'x':
        out.writeCharCode(_hex(2));
      case 'u':
        if (pos < end && source[pos] == '{') {
          final close = source.indexOf('}', pos);
          if (close < 0) fail('Bad \\u escape');
          final code = int.tryParse(
            source.substring(pos + 1, close),
            radix: 16,
          );
          if (code == null) fail('Bad \\u escape');
          out.writeCharCode(code);
          pos = close + 1;
        } else {
          out.writeCharCode(_hex(4));
        }
      case '\r':
        if (pos < end && source[pos] == '\n') pos++;
      case '\n':
        break; // line continuation
      default:
        out.write(e);
    }
  }

  int _hex(int digits) {
    final code = pos + digits <= end
        ? int.tryParse(source.substring(pos, pos + digits), radix: 16)
        : null;
    if (code == null) fail('Bad escape');
    pos += digits;
    return code;
  }

  _TemplateParts _template() {
    pos++;
    final quasis = <String>[];
    final expressions = <(int, int)>[];
    var out = StringBuffer();
    while (true) {
      if (pos >= end) fail('Unclosed template');
      final c = source[pos];
      if (c == '`') {
        pos++;
        quasis.add(out.toString());
        return _TemplateParts(quasis, expressions);
      }
      if (c == r'\') {
        pos++;
        _escape(out);
      } else if (source.startsWith(r'${', pos)) {
        quasis.add(out.toString());
        out = StringBuffer();
        final start = pos + 2;
        pos = _closingBrace(start);
        expressions.add((start, pos));
        pos++;
      } else {
        out.write(c);
        pos++;
      }
    }
  }

  /// The `}` closing a `${` whose expression starts at [from].
  int _closingBrace(int from) {
    final inner = _Lexer(source, from, end);
    var depth = 0;
    _Token? previous;
    while (true) {
      final newline = inner._skipSpace();
      if (inner.pos >= end) fail('Unclosed \${ in template', from);
      if (source[inner.pos] == '}' && depth == 0) return inner.pos;
      final token = inner._next(newline, previous);
      if (token.isPunct('{')) depth++;
      if (token.isPunct('}')) depth--;
      previous = token;
    }
  }

  (String, String) _regex() {
    pos++;
    final out = StringBuffer();
    var inClass = false;
    while (true) {
      if (pos >= end || source[pos] == '\n') {
        fail('Unclosed regular expression');
      }
      final c = source[pos++];
      if (c == r'\' && pos < end) {
        out
          ..write(c)
          ..write(source[pos++]);
        continue;
      }
      if (c == '[') inClass = true;
      if (c == ']') inClass = false;
      if (c == '/' && !inClass) break;
      out.write(c);
    }
    final flagsStart = pos;
    while (pos < end && _identPart.hasMatch(source[pos])) {
      pos++;
    }
    return (out.toString(), source.substring(flagsStart, pos));
  }
}

const _assignOps = {
  '=', '+=', '-=', '*=', '/=', '%=', '**=', '<<=', '>>=', '>>>=', '&=', //
  '|=', '^=', '&&=', '||=', '??=', //
};

const _binaryPrecedence = {
  '??': 1,
  '||': 2,
  '&&': 3,
  '|': 4,
  '^': 5,
  '&': 6,
  '==': 7,
  '!=': 7,
  '===': 7,
  '!==': 7,
  '<': 8,
  '>': 8,
  '<=': 8,
  '>=': 8,
  'instanceof': 8,
  'in': 8,
  '<<': 9,
  '>>': 9,
  '>>>': 9,
  '+': 10,
  '-': 10,
  '*': 11,
  '/': 11,
  '%': 11,
  '**': 12,
};

class _Parser {
  _Parser(this.source, this.tokens);

  final String source;
  final List<_Token> tokens;
  int index = 0;

  _Token get token => tokens[index];
  _Token peek([int ahead = 1]) =>
      tokens[(index + ahead).clamp(0, tokens.length - 1)];
  bool get atEnd => token.type == _T.eof;
  int get lastEnd => index == 0 ? 0 : tokens[index - 1].end;

  Never fail(String message, [_Token? at]) => throw FormatException(
    '$message (${jsPosition(source, (at ?? token).start)})',
  );

  _Token advance() => tokens[index++];

  bool accept(String punct) {
    if (!token.isPunct(punct)) return false;
    index++;
    return true;
  }

  void expect(String punct) {
    if (!accept(punct)) fail('Expected "$punct" but found $token');
  }

  bool acceptName(String name) {
    if (!token.isName(name)) return false;
    index++;
    return true;
  }

  String identifier() {
    if (token.type != _T.name) fail('Expected a name but found $token');
    return advance().value! as String;
  }

  /// Ends a statement: `;`, or a line break, `}` or the end before the next
  /// token.
  void semicolon() {
    if (accept(';')) return;
    if (token.isPunct('}') || atEnd || token.newlineBefore) return;
    fail('Unexpected $token; expected ";" or a new line');
  }

  // -------------------------------------------------------------------------
  // Statements

  JsStatement statement() {
    final start = token.start;
    final t = token;
    if (t.isPunct('{')) return block();
    if (t.isPunct(';')) {
      index++;
      return JsEmpty(start, lastEnd);
    }
    if (t.type == _T.name) {
      if (_shellCommand() case final command?) return command;
      switch (t.value) {
        case 'var' || 'const':
          return _declarationStatement();
        case 'let' when peek().type == _T.name || _patternStart(peek()):
          return _declarationStatement();
        case 'function':
          return _functionDeclaration();
        case 'async' when peek().isName('function') && !peek().newlineBefore:
          index++;
          return _functionDeclaration();
        case 'if':
          return _if();
        case 'for':
          return _for();
        case 'while':
          index++;
          expect('(');
          final test = expression();
          expect(')');
          final body = statement();
          return JsWhile(test, body, start, lastEnd);
        case 'do':
          index++;
          final body = statement();
          if (!acceptName('while')) fail('Expected "while"');
          expect('(');
          final test = expression();
          expect(')');
          accept(';');
          return JsDoWhile(body, test, start, lastEnd);
        case 'return':
          index++;
          final argument =
              token.isPunct(';') ||
                  token.isPunct('}') ||
                  atEnd ||
                  token.newlineBefore
              ? null
              : expression();
          semicolon();
          return JsReturn(argument, start, lastEnd);
        case 'break' || 'continue':
          index++;
          final label = token.type == _T.name && !token.newlineBefore
              ? identifier()
              : null;
          semicolon();
          return t.value == 'break'
              ? JsBreak(label, start, lastEnd)
              : JsContinue(label, start, lastEnd);
        case 'throw':
          index++;
          if (token.newlineBefore) fail('Line break after throw');
          final argument = expression();
          semicolon();
          return JsThrowStatement(argument, start, lastEnd);
        case 'try':
          return _try();
        case 'switch':
          return _switch();
        case 'class':
          fail('Classes are not supported; use functions and objects');
        case 'import' || 'export':
          fail('Modules are not supported');
      }
      if (peek().isPunct(':') && !_reserved.contains(t.value)) {
        final label = identifier();
        index++;
        final body = statement();
        return JsLabeled(label, body, start, lastEnd);
      }
    }
    final expr = expression();
    semicolon();
    return JsExpressionStatement(expr, start, lastEnd);
  }

  /// `use db` / `show collections` on one line, as mongosh takes them.
  JsStatement? _shellCommand() {
    final t = token;
    if (t.value != 'use' && t.value != 'show') return null;
    final next = peek();
    if (next.newlineBefore || next.type == _T.eof) return null;
    if (next.type != _T.name && next.type != _T.number) return null;
    // The rest of the line is the argument, so `use my-db` works.
    var eol = source.indexOf('\n', next.start);
    if (eol < 0) eol = source.length;
    var text = source.substring(next.start, eol);
    text = text.replaceFirst(RegExp(r'\s*(//.*)?$'), '');
    text = text.replaceFirst(RegExp(r'\s*;\s*$'), '');
    if (text.isEmpty || text.contains(RegExp(r'[\s()=]'))) return null;
    while (!atEnd && token.start < next.start + text.length) {
      index++;
    }
    accept(';');
    final callee = JsIdentifier(t.value! as String, t.start, t.end);
    final arg = JsLiteral(text, next.start, next.start + text.length);
    final call = JsCall(callee, [arg], false, t.start, arg.end);
    return JsExpressionStatement(call, t.start, lastEnd);
  }

  JsBlock block() {
    final start = token.start;
    expect('{');
    final body = <JsStatement>[];
    while (!accept('}')) {
      if (atEnd) fail('Missing "}"');
      body.add(statement());
    }
    return JsBlock(body, start, lastEnd);
  }

  JsVariableDeclaration _declarationStatement() {
    final declaration = _declaration();
    semicolon();
    declaration.end = lastEnd;
    return declaration;
  }

  JsVariableDeclaration _declaration({bool forHead = false}) {
    final start = token.start;
    final kind = identifier();
    final declarations = <JsDeclarator>[];
    do {
      final target = _bindingTarget();
      JsExpr? init;
      if (accept('=')) {
        init = assignment(noIn: forHead);
      } else if (kind == 'const' && !forHead) {
        fail('const $_targetName needs a value', tokens[index - 1]);
      }
      declarations.add(JsDeclarator(target, init));
    } while (accept(','));
    return JsVariableDeclaration(kind, declarations, start, lastEnd);
  }

  String get _targetName =>
      tokens[index - 1].type == _T.name ? '${tokens[index - 1].value}' : '';

  JsFunctionDeclaration _functionDeclaration() {
    final start = token.start;
    final function = _function(requireName: true);
    return JsFunctionDeclaration(function, start, lastEnd);
  }

  JsIf _if() {
    final start = token.start;
    index++;
    expect('(');
    final test = expression();
    expect(')');
    final then = statement();
    final otherwise = acceptName('else') ? statement() : null;
    return JsIf(test, then, otherwise, start, lastEnd);
  }

  JsStatement _for() {
    final start = token.start;
    index++;
    if (acceptName('await')) fail('for await is not supported');
    expect('(');
    JsStatement? init;
    if (token.isName('var') || token.isName('let') || token.isName('const')) {
      final kind = token.value! as String;
      if (peek(2).isName('of') ||
          peek(2).isName('in') ||
          _patternStart(peek())) {
        // for (const x of …) / for (const [k, v] of …)
        final save = index;
        index++;
        final target = _bindingTarget();
        if (token.isName('of') || token.isName('in')) {
          return _forEach(start, kind, target);
        }
        index = save;
      }
      init = _declaration(forHead: true);
      init.end = lastEnd;
    } else if (!token.isPunct(';')) {
      final exprStart = token.start;
      final expr = expression(noIn: true);
      if (token.isName('of') || token.isName('in')) {
        return _forEach(start, null, _toPattern(expr));
      }
      init = JsExpressionStatement(expr, exprStart, lastEnd);
    }
    expect(';');
    final test = token.isPunct(';') ? null : expression();
    expect(';');
    final update = token.isPunct(')') ? null : expression();
    expect(')');
    final body = statement();
    return JsFor(init, test, update, body, start, lastEnd);
  }

  JsForEach _forEach(int start, String? kind, JsPattern target) {
    final of = advance().value == 'of';
    final iterable = of ? assignment() : expression();
    expect(')');
    final body = statement();
    return JsForEach(
      of: of,
      kind: kind,
      target: target,
      iterable: iterable,
      body: body,
      start: start,
      end: lastEnd,
    );
  }

  JsTry _try() {
    final start = token.start;
    index++;
    final body = block();
    JsPattern? param;
    JsBlock? handler;
    JsBlock? finalizer;
    if (acceptName('catch')) {
      if (accept('(')) {
        param = _bindingTarget();
        expect(')');
      }
      handler = block();
    }
    if (acceptName('finally')) finalizer = block();
    if (handler == null && finalizer == null) {
      fail('Expected catch or finally');
    }
    return JsTry(
      block: body,
      param: param,
      handler: handler,
      finalizer: finalizer,
      start: start,
      end: lastEnd,
    );
  }

  JsSwitch _switch() {
    final start = token.start;
    index++;
    expect('(');
    final discriminant = expression();
    expect(')');
    expect('{');
    final cases = <JsSwitchCase>[];
    while (!accept('}')) {
      JsExpr? test;
      if (acceptName('default')) {
        expect(':');
      } else if (acceptName('case')) {
        test = expression();
        expect(':');
      } else {
        fail('Expected case or default');
      }
      final body = <JsStatement>[];
      while (!token.isName('case') &&
          !token.isName('default') &&
          !token.isPunct('}')) {
        if (atEnd) fail('Missing "}"');
        body.add(statement());
      }
      cases.add(JsSwitchCase(test, body));
    }
    return JsSwitch(discriminant, cases, start, lastEnd);
  }

  // -------------------------------------------------------------------------
  // Patterns

  static bool _patternStart(_Token t) => t.isPunct('[') || t.isPunct('{');

  /// A declared name or destructuring pattern, without a default.
  JsPattern _bindingTarget() {
    if (accept('[')) {
      final elements = <JsPattern?>[];
      JsPattern? rest;
      while (!accept(']')) {
        if (token.isPunct(',')) {
          index++;
          elements.add(null);
          continue;
        }
        if (accept('...')) {
          rest = _bindingTarget();
          expect(']');
          break;
        }
        elements.add(_bindingElement());
        if (!accept(',')) {
          expect(']');
          break;
        }
      }
      return JsArrayPattern(elements, rest);
    }
    if (accept('{')) {
      final properties = <JsObjectPatternProperty>[];
      JsPattern? rest;
      while (!accept('}')) {
        if (accept('...')) {
          rest = JsNamePattern(identifier());
          expect('}');
          break;
        }
        final (key, computed) = _propertyKey();
        final JsPattern value;
        if (accept(':')) {
          value = _bindingElement();
        } else {
          if (key == null) fail('Expected ":"');
          final name = JsNamePattern(key);
          value = accept('=') ? JsDefaultPattern(name, assignment()) : name;
        }
        properties.add(JsObjectPatternProperty(key, computed, value));
        if (!accept(',')) {
          expect('}');
          break;
        }
      }
      return JsObjectPattern(properties, rest);
    }
    final name = identifier();
    if (_reserved.contains(name)) fail('Unexpected "$name"', tokens[index - 1]);
    return JsNamePattern(name);
  }

  /// A binding target with an optional `= default`.
  JsPattern _bindingElement() {
    final target = _bindingTarget();
    return accept('=') ? JsDefaultPattern(target, assignment()) : target;
  }

  List<JsPattern> _params() {
    expect('(');
    final params = <JsPattern>[];
    while (!accept(')')) {
      if (accept('...')) {
        params.add(JsRestPattern(_bindingTarget()));
        expect(')');
        break;
      }
      params.add(_bindingElement());
      if (!accept(',')) {
        expect(')');
        break;
      }
    }
    return params;
  }

  /// Converts an expression parsed before `=` into an assignment target.
  JsPattern _toPattern(JsExpr expr) => switch (expr) {
    JsIdentifier(:final name) => JsNamePattern(name),
    final JsMember member => JsMemberPattern(member),
    JsAssign(operator: '=', :final target, :final value) => JsDefaultPattern(
      target,
      value,
    ),
    JsArrayLiteral(:final elements) => JsArrayPattern(
      [
        for (final e in elements)
          if (e is! JsSpread) e == null ? null : _toPattern(e),
      ],
      switch (elements.lastOrNull) {
        JsSpread(:final argument) => _toPattern(argument),
        _ => null,
      },
    ),
    JsObjectLiteral(:final properties) => JsObjectPattern(
      [
        for (final p in properties)
          if (!p.spread)
            JsObjectPatternProperty(p.key, p.computed, _toPattern(p.value!)),
      ],
      switch (properties.lastOrNull) {
        JsProperty(spread: true, :final value) => _toPattern(value!),
        _ => null,
      },
    ),
    _ => throw FormatException(
      'Invalid assignment target (${jsPosition(source, expr.start)})',
    ),
  };

  // -------------------------------------------------------------------------
  // Expressions

  JsExpr expression({bool noIn = false}) {
    final start = token.start;
    final first = assignment(noIn: noIn);
    if (!token.isPunct(',')) return first;
    final list = [first];
    while (accept(',')) {
      list.add(assignment(noIn: noIn));
    }
    return JsSequence(list, start, lastEnd);
  }

  JsExpr assignment({bool noIn = false}) {
    if (_arrowAhead()) return _arrow();
    final start = token.start;
    final left = _conditional(noIn);
    if (token.type == _T.punct && _assignOps.contains(token.value)) {
      final op = advance().value! as String;
      final JsPattern target;
      if (op == '=') {
        target = _toPattern(left);
      } else if (left is JsIdentifier) {
        target = JsNamePattern(left.name);
      } else if (left is JsMember) {
        target = JsMemberPattern(left);
      } else {
        fail('Invalid assignment target');
      }
      final value = assignment(noIn: noIn);
      return JsAssign(op, target, value, start, lastEnd);
    }
    return left;
  }

  bool _arrowAhead() {
    var i = index;
    if (tokens[i].isName('async') &&
        !tokens[i + 1].newlineBefore &&
        (tokens[i + 1].type == _T.name || tokens[i + 1].isPunct('('))) {
      i++;
    }
    final t = tokens[i];
    if (t.type == _T.name) {
      return tokens[i + 1].isPunct('=>') && !tokens[i + 1].newlineBefore;
    }
    if (!t.isPunct('(')) return false;
    var depth = 0;
    for (var j = i; j < tokens.length; j++) {
      final tj = tokens[j];
      if (tj.isPunct('(') || tj.isPunct('[') || tj.isPunct('{')) depth++;
      if (tj.isPunct(')') || tj.isPunct(']') || tj.isPunct('}')) {
        depth--;
        if (depth == 0) {
          final next = tokens[j + 1];
          return next.isPunct('=>') && !next.newlineBefore;
        }
      }
      if (tj.type == _T.eof) return false;
    }
    return false;
  }

  JsFunction _arrow() {
    final start = token.start;
    if (token.isName('async') && !peek().isPunct('=>')) index++;
    final params = token.type == _T.name
        ? [JsNamePattern(identifier())]
        : _params();
    expect('=>');
    final JsNode body = token.isPunct('{') ? block() : assignment();
    return JsFunction(
      name: null,
      params: params,
      body: body,
      arrow: true,
      start: start,
      end: lastEnd,
    );
  }

  JsFunction _function({bool requireName = false}) {
    final start = token.start;
    if (!acceptName('function')) fail('Expected "function"');
    if (accept('*')) fail('Generators are not supported');
    final name = token.type == _T.name ? identifier() : null;
    if (requireName && name == null) fail('Expected a function name');
    final params = _params();
    final body = block();
    return JsFunction(
      name: name,
      params: params,
      body: body,
      arrow: false,
      start: start,
      end: lastEnd,
    );
  }

  JsExpr _conditional(bool noIn) {
    final start = token.start;
    final test = _binary(1, noIn);
    if (!accept('?')) return test;
    final then = assignment();
    expect(':');
    final otherwise = assignment(noIn: noIn);
    return JsConditional(test, then, otherwise, start, lastEnd);
  }

  int? _precedence(_Token t, bool noIn) {
    if (t.type == _T.punct) return _binaryPrecedence[t.value];
    if (t.isName('instanceof')) return 8;
    if (t.isName('in') && !noIn) return 8;
    return null;
  }

  /// Precedence climbing; `**` is right-associative.
  JsExpr _binary(int minPrecedence, bool noIn) {
    final start = token.start;
    var left = _unary();
    while (true) {
      final precedence = _precedence(token, noIn);
      if (precedence == null || precedence < minPrecedence) return left;
      final op = advance().value! as String;
      final right = _binary(op == '**' ? precedence : precedence + 1, noIn);
      left = op == '&&' || op == '||' || op == '??'
          ? JsLogical(op, left, right, start, lastEnd)
          : JsBinary(op, left, right, start, lastEnd);
    }
  }

  JsExpr _unary() {
    final start = token.start;
    final t = token;
    if (t.type == _T.punct && const {'!', '-', '+', '~'}.contains(t.value)) {
      index++;
      return JsUnary(t.value! as String, _unary(), start, lastEnd);
    }
    if (t.isPunct('++') || t.isPunct('--')) {
      index++;
      return JsUpdate(t.value! as String, true, _unary(), start, lastEnd);
    }
    if (t.type == _T.name &&
        const {'typeof', 'void', 'delete'}.contains(t.value)) {
      index++;
      return JsUnary(t.value! as String, _unary(), start, lastEnd);
    }
    if (t.isName('await') && !_endsExpression(peek())) {
      index++;
      return JsAwait(_unary(), start, lastEnd);
    }
    final expr = _leftHandSide();
    if ((token.isPunct('++') || token.isPunct('--')) && !token.newlineBefore) {
      final op = advance().value! as String;
      return JsUpdate(op, false, expr, start, lastEnd);
    }
    return expr;
  }

  static bool _endsExpression(_Token t) =>
      t.type == _T.eof ||
      t.isPunct(')') ||
      t.isPunct(';') ||
      t.isPunct(',') ||
      t.isPunct('=');

  JsExpr _leftHandSide() {
    final start = token.start;
    var expr = token.isName('new') ? _new() : _primary();
    var optional = false;
    while (true) {
      if (accept('.')) {
        expr = JsMember(expr, _propertyName(), false, false, start, lastEnd);
      } else if (accept('?.')) {
        optional = true;
        if (accept('(')) {
          expr = JsCall(expr, _arguments(), true, start, lastEnd);
        } else if (accept('[')) {
          final property = expression();
          expect(']');
          expr = JsMember(expr, property, true, true, start, lastEnd);
        } else {
          expr = JsMember(expr, _propertyName(), false, true, start, lastEnd);
        }
      } else if (accept('[')) {
        final property = expression();
        expect(']');
        expr = JsMember(expr, property, true, false, start, lastEnd);
      } else if (accept('(')) {
        expr = JsCall(expr, _arguments(), false, start, lastEnd);
      } else if (token.type == _T.template) {
        fail('Tagged templates are not supported');
      } else {
        break;
      }
    }
    return optional ? JsOptionalChain(expr, start, lastEnd) : expr;
  }

  JsExpr _new() {
    final start = token.start;
    index++;
    if (accept('.')) {
      if (identifier() != 'target') fail('Expected new.target');
      return JsIdentifier('undefined', start, lastEnd);
    }
    var callee = token.isName('new') ? _new() : _primary();
    while (true) {
      if (accept('.')) {
        callee = JsMember(
          callee,
          _propertyName(),
          false,
          false,
          start,
          lastEnd,
        );
      } else if (accept('[')) {
        final property = expression();
        expect(']');
        callee = JsMember(callee, property, true, false, start, lastEnd);
      } else {
        break;
      }
    }
    final args = accept('(') ? _arguments() : const <JsExpr>[];
    return JsNew(callee, args, start, lastEnd);
  }

  /// After `.`: any name, keywords included (`cursor.next`, `p.default`).
  String _propertyName() {
    if (token.type != _T.name) fail('Expected a property name');
    return advance().value! as String;
  }

  /// Arguments after `(`, through `)`.
  List<JsExpr> _arguments() {
    final args = <JsExpr>[];
    while (!accept(')')) {
      if (token.isPunct('...')) {
        final start = advance().start;
        args.add(JsSpread(assignment(), start, lastEnd));
      } else {
        args.add(assignment());
      }
      if (!accept(',')) {
        expect(')');
        break;
      }
    }
    return args;
  }

  JsExpr _primary() {
    final t = token;
    final start = t.start;
    switch (t.type) {
      case _T.number || _T.string:
        index++;
        return JsLiteral(t.value, start, t.end);
      case _T.regex:
        index++;
        final (pattern, flags) = t.value! as (String, String);
        return JsRegexLiteral(pattern, flags, start, t.end);
      case _T.template:
        index++;
        final parts = t.value! as _TemplateParts;
        return JsTemplate(
          parts.quasis,
          [
            for (final (from, to) in parts.expressions)
              _subExpression(from, to),
          ],
          start,
          t.end,
        );
      case _T.name:
        switch (t.value) {
          case 'true' || 'false':
            index++;
            return JsLiteral(t.value == 'true', start, t.end);
          case 'null':
            index++;
            return JsLiteral(null, start, t.end);
          case 'this':
            index++;
            return JsThis(start, t.end);
          case 'function':
            return _function();
          case 'async' when peek().isName('function'):
            index++;
            return _function();
          case 'class':
            fail('Classes are not supported; use functions and objects');
        }
        if (_reserved.contains(t.value)) fail('Unexpected "${t.value}"');
        index++;
        return JsIdentifier(t.value! as String, start, t.end);
      case _T.punct:
        if (accept('(')) {
          final expr = expression();
          expect(')');
          return expr;
        }
        if (t.isPunct('[')) return _array();
        if (t.isPunct('{')) return _object();
      case _T.eof:
        fail('Unexpected end of script');
    }
    fail('Unexpected $t');
  }

  JsExpr _subExpression(int from, int to) {
    final parser = _Parser(source, _Lexer(source, from, to).tokens());
    final expr = parser.expression();
    if (!parser.atEnd) parser.fail('Unexpected ${parser.token}');
    return expr;
  }

  JsArrayLiteral _array() {
    final start = token.start;
    expect('[');
    final elements = <JsExpr?>[];
    while (!accept(']')) {
      if (token.isPunct(',')) {
        index++;
        elements.add(null);
        continue;
      }
      if (token.isPunct('...')) {
        final spreadStart = advance().start;
        elements.add(JsSpread(assignment(), spreadStart, lastEnd));
      } else {
        elements.add(assignment());
      }
      if (!accept(',')) {
        expect(']');
        break;
      }
    }
    return JsArrayLiteral(elements, start, lastEnd);
  }

  /// A property key: a name, string or number, or `[expr]`.
  (String?, JsExpr?) _propertyKey() {
    final t = token;
    switch (t.type) {
      case _T.name || _T.string:
        index++;
        return (t.value! as String, null);
      case _T.number:
        index++;
        return (_numberKey(t.value! as num), null);
      default:
        if (accept('[')) {
          final computed = assignment();
          expect(']');
          return (null, computed);
        }
        fail('Expected a property name but found $t');
    }
  }

  static String _numberKey(num n) =>
      n is double && n == n.truncateToDouble() ? '${n.toInt()}' : '$n';

  JsObjectLiteral _object() {
    final start = token.start;
    expect('{');
    final properties = <JsProperty>[];
    while (!accept('}')) {
      if (token.isPunct('...')) {
        index++;
        properties.add(JsProperty(value: assignment(), spread: true));
      } else {
        if ((token.isName('get') || token.isName('set')) &&
            (peek().type == _T.name || peek().type == _T.string) &&
            peek(2).isPunct('(')) {
          fail('Getters and setters are not supported');
        }
        if (token.isName('async') &&
            peek().type == _T.name &&
            !peek().newlineBefore) {
          index++;
        }
        final keyToken = token;
        final (key, computed) = _propertyKey();
        if (accept(':')) {
          properties.add(
            JsProperty(key: key, computed: computed, value: assignment()),
          );
        } else if (token.isPunct('(')) {
          // Method: name(params) { … }
          final params = _params();
          final body = block();
          properties.add(
            JsProperty(
              key: key,
              computed: computed,
              value: JsFunction(
                name: key,
                params: params,
                body: body,
                arrow: false,
                start: keyToken.start,
                end: lastEnd,
              ),
            ),
          );
        } else {
          if (keyToken.type != _T.name || key == null) {
            fail('Expected ":"');
          }
          JsExpr value = JsIdentifier(key, keyToken.start, keyToken.end);
          if (accept('=')) {
            // Only valid as a destructuring target: ({ a = 1 } = o).
            value = JsAssign(
              '=',
              JsNamePattern(key),
              assignment(),
              keyToken.start,
              lastEnd,
            );
          }
          properties.add(JsProperty(key: key, value: value));
        }
      }
      if (!accept(',')) {
        expect('}');
        break;
      }
    }
    return JsObjectLiteral(properties, start, lastEnd);
  }
}

/// Words that can't be variable names.
const _reserved = {
  'break', 'case', 'catch', 'class', 'const', 'continue', 'debugger', //
  'default', 'delete', 'do', 'else', 'export', 'extends', 'finally', 'for', //
  'function', 'if', 'import', 'in', 'instanceof', 'new', 'return', 'super', //
  'switch', 'this', 'throw', 'try', 'typeof', 'var', 'void', 'while', //
  'with', 'yield', 'enum', 'true', 'false', 'null', //
};
