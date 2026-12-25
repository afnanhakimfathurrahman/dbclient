/// A tree-walking interpreter for [parseJs]'s JavaScript.
///
/// It is asynchronous inside: every expression is awaited, so a host
/// function (a database call) can take its time while the script reads like
/// synchronous mongosh code: `db.c.find().toArray()` needs no `await`.
///
/// JavaScript values are Dart values: numbers are [int] (while exact) or
/// [double], strings [String], arrays [List], objects [Map] with string
/// keys, `null` is null and `undefined` is [jsUndefined]. Dates are
/// [JsDate] and regexes [JsRegExp] (mutable, like JavaScript's); BSON
/// values (ObjectId, Long…) pass through as their mongo_dart types.
/// [toJs] and [toBson] convert at the boundary with the driver.
///
/// Scripts can't reach files, the network or processes: the only way out is
/// what the host defines.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:decimal/decimal.dart';
import 'package:fixnum/fixnum.dart';
import 'package:mongo_dart/mongo_dart.dart'
    show BsonBinary, DbRef, JsCode, ObjectId, Timestamp;
import 'package:uuid/uuid.dart';

import 'js_ast.dart';
import 'js_builtins.dart';
import 'js_parser.dart';

/// JavaScript's `undefined`.
const Object jsUndefined = _Undefined();

class _Undefined {
  const _Undefined();

  @override
  String toString() => 'undefined';
}

bool _nullish(Object? value) => value == null || identical(value, jsUndefined);

/// A JavaScript `Date`: milliseconds since the epoch, NaN when invalid.
class JsDate {
  JsDate(this.time);

  JsDate.fromDateTime(DateTime value) : time = value.millisecondsSinceEpoch;

  num time;

  bool get valid => time.isFinite;

  DateTime get utc =>
      DateTime.fromMillisecondsSinceEpoch(time.toInt(), isUtc: true);

  @override
  String toString() => valid ? utc.toIso8601String() : 'Invalid Date';
}

/// A JavaScript regex: its source, flags and `lastIndex` for `g`/`y`.
class JsRegExp {
  JsRegExp(this.source, this.flags)
    : regExp = RegExp(
        source,
        caseSensitive: !flags.contains('i'),
        multiLine: flags.contains('m'),
        dotAll: flags.contains('s'),
        unicode: flags.contains('u'),
      );

  factory JsRegExp.fromRegExp(RegExp value) => JsRegExp(
    value.pattern,
    [
      if (!value.isCaseSensitive) 'i',
      if (value.isMultiLine) 'm',
      if (value.isDotAll) 's',
    ].join(),
  );

  final String source;
  final String flags;
  final RegExp regExp;
  int lastIndex = 0;

  bool get global => flags.contains('g');

  @override
  String toString() => '/$source/$flags';
}

/// Something callable from scripts.
sealed class JsCallable {
  /// Properties set on the function (`Date.now`, `f.cache = …`).
  final props = <String, Object?>{};

  String get name;
}

typedef JsNativeImpl = FutureOr<Object?> Function(
  JsInterpreter js,
  Object? self,
  List<Object?> args,
);

/// A function implemented in Dart.
class JsNativeFunction extends JsCallable {
  JsNativeFunction(
    this.name,
    this.impl, {
    this.construct,
    this.hasInstance,
    Map<String, Object?> properties = const {},
  }) {
    props.addAll(properties);
  }

  @override
  final String name;
  final JsNativeImpl impl;

  /// What `new Name(…)` does; null means it is called like [impl].
  final JsNativeImpl? construct;

  /// What `x instanceof Name` checks.
  final bool Function(Object? value)? hasInstance;
}

/// A function defined in the script.
class JsClosure extends JsCallable {
  JsClosure(this.node, this.scope, this.source, this.thisValue);

  final JsFunction node;
  final JsScope scope;
  final String source;

  /// For arrows: the `this` where they were defined.
  final Object? thisValue;

  @override
  String get name => node.name ?? '';

  String get code => source.substring(node.start, node.end);
}

/// `f.bind(self, …args)`.
class JsBoundFunction extends JsCallable {
  JsBoundFunction(this.target, this.self, this.args);

  final Object target;
  final Object? self;
  final List<Object?> args;

  @override
  String get name {
    final target = this.target;
    return 'bound ${target is JsCallable ? target.name : ''}';
  }
}

/// An object provided by the host (a database, a collection, a cursor):
/// its properties come from Dart.
abstract class JsHostObject {
  /// The property, or [jsUndefined].
  FutureOr<Object?> getProperty(JsInterpreter js, String name);

  /// Assigning a property; by default not allowed.
  void setProperty(String name, Object? value) =>
      throw jsTypeError('Cannot set $name on $this');

  /// The values `for…of` and spreading go through; null if not iterable.
  Future<List<Object?>>? iterate(JsInterpreter js) => null;
}

/// A value thrown by a script (or a [JsError] raised by the interpreter),
/// with where it was thrown.
class JsThrow implements Exception {
  JsThrow(this.value, [this.offset]);

  final Object? value;
  int? offset;

  /// `TypeError: x is not a function`, or the thrown value.
  String describe() {
    final value = this.value;
    if (value is Map && jsErrorName(value) != null) {
      final message = value['message'];
      return '${value['name'] ?? 'Error'}'
          '${_nullish(message) || message == '' ? '' : ': $message'}';
    }
    return 'Uncaught ${jsInspect(value)}';
  }

  @override
  String toString() => describe();
}

/// Thrown when the run is cancelled; scripts can't catch it.
class JsCancelled implements Exception {
  const JsCancelled();

  @override
  String toString() => 'Cancelled';
}

final _errorNames = Expando<String>('error');

/// The error class of [value] (`TypeError`…) if it is an error object.
String? jsErrorName(Object value) => _errorNames[value];

/// A new error object, as `new [name](message)` makes.
Map<String, Object?> jsErrorObject(
  String name,
  String message, [
  Map<String, Object?> extra = const {},
]) {
  final error = <String, Object?>{'name': name, 'message': message, ...extra};
  _errorNames[error] = name;
  return error;
}

JsThrow jsError(String name, String message) =>
    JsThrow(jsErrorObject(name, message));
JsThrow jsTypeError(String message) => jsError('TypeError', message);
JsThrow jsRangeError(String message) => jsError('RangeError', message);

/// A variable scope.
class JsScope {
  JsScope(this.parent, {this.function = false, this.thisValue = jsUndefined});

  final JsScope? parent;

  /// A function's (or the script's) scope: `var` declares here, and it
  /// holds `this`.
  final bool function;
  final Object? thisValue;
  final _vars = <String, _Binding>{};

  _Binding? _lookup(String name) {
    for (JsScope? s = this; s != null; s = s.parent) {
      final binding = s._vars[name];
      if (binding != null) return binding;
    }
    return null;
  }

  JsScope get functionScope {
    var s = this;
    while (!s.function && s.parent != null) {
      s = s.parent!;
    }
    return s;
  }

  void declare(String name, Object? value, {bool constant = false}) =>
      _vars[name] = _Binding(value, constant: constant);
}

class _Binding {
  _Binding(this.value, {this.constant = false});

  Object? value;
  final bool constant;
}

enum _Flow { breaking, continuing, returning }

/// How a statement ended, if not normally.
class _Completion {
  const _Completion(this.flow, [this.value, this.label]);

  final _Flow flow;
  final Object? value;
  final String? label;
}

const _break = _Completion(_Flow.breaking);
const _continue = _Completion(_Flow.continuing);

class _ShortCircuit implements Exception {
  const _ShortCircuit();
}

/// Runs scripts. One interpreter keeps its globals between [run]s.
class JsInterpreter {
  JsInterpreter({bool Function()? isCancelled})
    : _isCancelled = isCancelled ?? (() => false) {
    installBuiltins(this);
  }

  final bool Function() _isCancelled;

  /// The script scope; hosts [define] their globals here.
  final globals = JsScope(null, function: true);

  /// Source of the script running, for error positions and function text.
  String _source = '';
  String get source => _source;

  /// Where evaluation is, for error positions.
  int _at = 0;

  int _steps = 0;
  int _depth = 0;

  static const maxDepth = 2000;

  void define(String name, Object? value) => globals.declare(name, value);

  bool get cancelled => _isCancelled();

  /// Runs [program]'s statements; [onValue] gets each top-level expression
  /// statement's value. Throws [JsThrow] for an uncaught error, with its
  /// offset in the source.
  Future<void> run(
    JsProgram program, {
    FutureOr<void> Function(JsStatement statement, Object? value)? onValue,
  }) async {
    _source = program.source;
    _hoist(program.body, globals);
    for (final statement in program.body) {
      await runTopLevel(statement, onValue: onValue);
    }
  }

  /// Runs one top-level statement of the current program.
  Future<void> runTopLevel(
    JsStatement statement, {
    FutureOr<void> Function(JsStatement statement, Object? value)? onValue,
  }) async {
    try {
      if (statement is JsExpressionStatement) {
        _at = statement.start;
        final value = await eval(statement.expression, globals);
        await onValue?.call(statement, value);
        return;
      }
      final completion = await _exec(statement, globals);
      if (completion != null && completion.flow != _Flow.returning) {
        throw jsError('SyntaxError', 'Illegal ${completion.flow.name}');
      }
    } on JsThrow catch (e) {
      e.offset ??= _at;
      rethrow;
    }
  }

  /// Prepares running [program] with [run]'s statements one at a time.
  void begin(JsProgram program) {
    _source = program.source;
    _hoist(program.body, globals);
  }

  Never _fail(JsThrow error, JsNode at) {
    error.offset = at.start;
    throw error;
  }

  /// Gives the event loop a turn now and then (so the UI stays responsive
  /// during long loops) and stops when cancelled.
  Future<void>? _tick() {
    if (_isCancelled()) throw const JsCancelled();
    if ((++_steps & 1023) != 0) return null;
    return Future<void>.delayed(Duration.zero).then((_) {
      if (_isCancelled()) throw const JsCancelled();
    });
  }

  // -------------------------------------------------------------------------
  // Statements

  /// Declares `var`s and function declarations of [body] in [scope] before
  /// it runs, as JavaScript hoists them.
  void _hoist(List<JsStatement> body, JsScope scope) {
    final functionScope = scope.functionScope;
    void declareVar(String name) {
      if (!functionScope._vars.containsKey(name)) {
        functionScope.declare(name, jsUndefined);
      }
    }

    void vars(JsStatement s) {
      switch (s) {
        case JsVariableDeclaration(kind: 'var', :final declarations):
          for (final d in declarations) {
            for (final name in _names(d.target)) {
              declareVar(name);
            }
          }
        case JsBlock(:final body):
          body.forEach(vars);
        case JsIf(:final then, :final otherwise):
          vars(then);
          if (otherwise != null) vars(otherwise);
        case JsFor(:final init, :final body):
          if (init != null) vars(init);
          vars(body);
        case JsForEach(kind: 'var', :final target, :final body):
          _names(target).forEach(declareVar);
          vars(body);
        case JsForEach(:final body) ||
            JsWhile(:final body) ||
            JsDoWhile(:final body) ||
            JsLabeled(:final body):
          vars(body);
        case JsTry(:final block, :final handler, :final finalizer):
          vars(block);
          if (handler != null) vars(handler);
          if (finalizer != null) vars(finalizer);
        case JsSwitch(:final cases):
          for (final c in cases) {
            c.body.forEach(vars);
          }
        default:
          break;
      }
    }

    body.forEach(vars);
    for (final s in body) {
      if (s is JsFunctionDeclaration) {
        scope.declare(s.function.name!, _closure(s.function, scope));
      }
    }
  }

  static Iterable<String> _names(JsPattern pattern) sync* {
    switch (pattern) {
      case JsNamePattern(:final name):
        yield name;
      case JsMemberPattern():
        break;
      case JsDefaultPattern(:final target) || JsRestPattern(:final target):
        yield* _names(target);
      case JsArrayPattern(:final elements, :final rest):
        for (final e in elements) {
          if (e != null) yield* _names(e);
        }
        if (rest != null) yield* _names(rest);
      case JsObjectPattern(:final properties, :final rest):
        for (final p in properties) {
          yield* _names(p.value);
        }
        if (rest != null) yield* _names(rest);
    }
  }

  JsClosure _closure(JsFunction node, JsScope scope) =>
      JsClosure(node, scope, _source, node.arrow ? _thisOf(scope) : null);

  static Object? _thisOf(JsScope scope) => scope.functionScope.thisValue;

  Future<_Completion?> _block(List<JsStatement> body, JsScope scope) async {
    _hoist(body, scope);
    for (final s in body) {
      final completion = await _exec(s, scope);
      if (completion != null) return completion;
    }
    return null;
  }

  Future<_Completion?> _exec(JsStatement s, JsScope scope) async {
    _at = s.start;
    switch (s) {
      case JsExpressionStatement(:final expression):
        await eval(expression, scope);
        return null;
      case JsVariableDeclaration(:final kind, :final declarations):
        for (final d in declarations) {
          final init = d.init;
          final value = init == null ? jsUndefined : await eval(init, scope);
          if (init == null && kind == 'var') continue;
          await bind(
            d.target,
            value,
            kind == 'var' ? scope.functionScope : scope,
            declare: kind,
          );
        }
        return null;
      case JsFunctionDeclaration():
        return null; // hoisted
      case JsEmpty():
        return null;
      case JsBlock(:final body):
        return _block(body, JsScope(scope));
      case JsIf(:final test, :final then, :final otherwise):
        if (jsTruthy(await eval(test, scope))) return _exec(then, scope);
        return otherwise == null ? null : _exec(otherwise, scope);
      case JsReturn(:final argument):
        return _Completion(
          _Flow.returning,
          argument == null ? jsUndefined : await eval(argument, scope),
        );
      case JsBreak(:final label):
        return label == null
            ? _break
            : _Completion(_Flow.breaking, null, label);
      case JsContinue(:final label):
        return label == null
            ? _continue
            : _Completion(_Flow.continuing, null, label);
      case JsThrowStatement(:final argument):
        final value = await eval(argument, scope);
        _fail(JsThrow(value), s);
      case JsTry():
        return _try(s, scope);
      case JsSwitch():
        return _switch(s, scope);
      case JsLabeled():
        return _labeled(s, scope, {s.label});
      case JsFor() || JsForEach() || JsWhile() || JsDoWhile():
        return _loop(s, scope, const {});
    }
  }

  Future<_Completion?> _labeled(
    JsLabeled s,
    JsScope scope,
    Set<String> labels,
  ) async {
    final body = s.body;
    final _Completion? completion;
    if (body is JsLabeled) {
      completion = await _labeled(body, scope, {...labels, body.label});
    } else if (body is JsFor ||
        body is JsForEach ||
        body is JsWhile ||
        body is JsDoWhile) {
      completion = await _loop(body, scope, labels);
    } else {
      completion = await _exec(body, scope);
    }
    if (completion != null &&
        completion.flow == _Flow.breaking &&
        labels.contains(completion.label)) {
      return null;
    }
    return completion;
  }

  /// What a loop does with its body's [completion]: null to go on, else
  /// (break, return, or continue/break of an outer label) a completion to
  /// stop with: [_break] itself means just leave this loop.
  _Completion? _afterBody(_Completion? completion, Set<String> labels) {
    if (completion == null) return null;
    switch (completion.flow) {
      case _Flow.continuing
          when completion.label == null || labels.contains(completion.label):
        return null;
      case _Flow.breaking when completion.label == null:
        return _break;
      default:
        return completion;
    }
  }

  Future<_Completion?> _loop(
    JsStatement s,
    JsScope scope,
    Set<String> labels,
  ) async {
    _Completion? leave(_Completion c) => identical(c, _break) ? null : c;
    switch (s) {
      case JsWhile(:final test, :final body):
        while (jsTruthy(await eval(test, scope))) {
          if (_tick() case final pause?) await pause;
          final c = _afterBody(await _exec(body, scope), labels);
          if (c != null) return leave(c);
        }
      case JsDoWhile(:final body, :final test):
        do {
          if (_tick() case final pause?) await pause;
          final c = _afterBody(await _exec(body, scope), labels);
          if (c != null) return leave(c);
        } while (jsTruthy(await eval(test, scope)));
      case JsFor(:final init, :final test, :final update, :final body):
        var loopScope = JsScope(scope);
        if (init != null) await _exec(init, loopScope);
        final perIteration =
            init is JsVariableDeclaration && init.kind != 'var';
        while (test == null || jsTruthy(await eval(test, loopScope))) {
          if (_tick() case final pause?) await pause;
          final c = _afterBody(await _exec(body, loopScope), labels);
          if (c != null) return leave(c);
          if (perIteration) {
            // Closures made in the body keep their iteration's `let`.
            final next = JsScope(scope);
            next._vars.addAll({
              for (final e in loopScope._vars.entries)
                e.key: _Binding(e.value.value, constant: e.value.constant),
            });
            loopScope = next;
          }
          if (update != null) await eval(update, loopScope);
        }
      case JsForEach(:final of, :final kind, :final target, :final iterable):
        final source = await eval(iterable, scope);
        final List<Object?> items;
        if (of) {
          items = await iterate(source);
        } else {
          items = switch (source) {
            final Map<Object?, Object?> map => map.keys.toList(),
            final List<Object?> list => [
              for (var i = 0; i < list.length; i++) '$i',
            ],
            final String text => [for (var i = 0; i < text.length; i++) '$i'],
            _ => const [],
          };
        }
        for (final item in items) {
          if (_tick() case final pause?) await pause;
          final iterationScope = JsScope(scope);
          if (kind == null) {
            await bind(target, item, scope);
          } else {
            await bind(
              target,
              item,
              kind == 'var' ? scope.functionScope : iterationScope,
              declare: kind,
            );
          }
          final c = _afterBody(await _exec(s.body, iterationScope), labels);
          if (c != null) return leave(c);
        }
      default:
        throw StateError('Not a loop');
    }
    return null;
  }

  Future<_Completion?> _try(JsTry s, JsScope scope) async {
    _Completion? completion;
    Object? pending;
    StackTrace? pendingStack;
    try {
      completion = await _block(s.block.body, JsScope(scope));
    } on JsCancelled {
      rethrow;
    } catch (error, stack) {
      final handler = s.handler;
      if (handler == null || cancelled) {
        pending = error;
        pendingStack = stack;
      } else {
        try {
          final catchScope = JsScope(scope);
          if (s.param case final param?) {
            await bind(
              param,
              _caught(error, stack),
              catchScope,
              declare: 'let',
            );
          }
          completion = await _block(handler.body, catchScope);
        } catch (e, st) {
          pending = e;
          pendingStack = st;
        }
      }
    }
    if (s.finalizer case final finalizer? when !cancelled) {
      final c = await _block(finalizer.body, JsScope(scope));
      // A return or break in finally wins (the pending error is dropped).
      if (c != null) return c;
    }
    if (pending != null) Error.throwWithStackTrace(pending, pendingStack!);
    return completion;
  }

  /// The script value for a caught Dart error.
  Object? _caught(Object error, StackTrace stack) => switch (error) {
    JsThrow(:final value) => value,
    _ when hostErrorToJs != null =>
      hostErrorToJs!(error) ?? Error.throwWithStackTrace(error, stack),
    _ => Error.throwWithStackTrace(error, stack),
  };

  /// Turns host errors (e.g. a server error) into catchable script values;
  /// null leaves the error uncatchable.
  Object? Function(Object error)? hostErrorToJs;

  Future<_Completion?> _switch(JsSwitch s, JsScope scope) async {
    final value = await eval(s.discriminant, scope);
    final inner = JsScope(scope);
    var matched = -1;
    for (final (i, c) in s.cases.indexed) {
      final test = c.test;
      if (test != null && jsStrictEquals(value, await eval(test, inner))) {
        matched = i;
        break;
      }
    }
    if (matched == -1) {
      matched = s.cases.indexWhere((c) => c.test == null);
      if (matched == -1) return null;
    }
    for (final c in s.cases.skip(matched)) {
      final completion = await _block(c.body, inner);
      if (completion == null) continue;
      if (completion.flow == _Flow.breaking && completion.label == null) {
        return null;
      }
      return completion;
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // Patterns

  /// Binds [value] to [pattern]: declares in [scope] when [declare] is
  /// var/let/const, else assigns to existing variables and members.
  Future<void> bind(
    JsPattern pattern,
    Object? value,
    JsScope scope, {
    String? declare,
  }) async {
    switch (pattern) {
      case JsNamePattern(:final name):
        if (declare != null) {
          scope.declare(name, value, constant: declare == 'const');
        } else {
          assignVariable(scope, name, value);
        }
      case JsMemberPattern(:final member):
        final object = await eval(member.object, scope);
        final key = member.computed
            ? await eval(member.property as JsExpr, scope)
            : member.property;
        setProperty(object, key, value);
      case JsDefaultPattern(:final target, value: final fallback):
        await bind(
          target,
          identical(value, jsUndefined) ? await eval(fallback, scope) : value,
          scope,
          declare: declare,
        );
      case JsRestPattern(:final target):
        await bind(target, value, scope, declare: declare);
      case JsArrayPattern(:final elements, :final rest):
        final items = await iterate(value);
        for (final (i, element) in elements.indexed) {
          if (element == null) continue;
          await bind(
            element,
            i < items.length ? items[i] : jsUndefined,
            scope,
            declare: declare,
          );
        }
        if (rest != null) {
          await bind(
            rest,
            items.length > elements.length
                ? items.sublist(elements.length)
                : <Object?>[],
            scope,
            declare: declare,
          );
        }
      case JsObjectPattern(:final properties, :final rest):
        if (_nullish(value)) {
          throw jsTypeError('Cannot destructure ${jsToString(value)}');
        }
        final used = <String>{};
        for (final p in properties) {
          final key = p.key ?? jsPropertyKey(await eval(p.computed!, scope));
          used.add(key);
          await bind(
            p.value,
            await getProperty(value, key),
            scope,
            declare: declare,
          );
        }
        if (rest != null) {
          await bind(
            rest,
            <String, Object?>{
              if (value is Map)
                for (final e in value.entries)
                  if (!used.contains('${e.key}')) '${e.key}': e.value,
            },
            scope,
            declare: declare,
          );
        }
    }
  }

  void assignVariable(JsScope scope, String name, Object? value) {
    final binding = scope._lookup(name);
    if (binding == null) {
      // Like sloppy-mode JavaScript (and mongosh): a new global.
      globals.declare(name, value);
      return;
    }
    if (binding.constant) {
      throw jsTypeError('Assignment to constant variable "$name"');
    }
    binding.value = value;
  }

  // -------------------------------------------------------------------------
  // Expressions

  Future<Object?> eval(JsExpr e, JsScope scope) async {
    switch (e) {
      case JsLiteral(:final value):
        return value;
      case JsIdentifier(:final name):
        final binding = scope._lookup(name);
        if (binding == null) {
          _fail(jsError('ReferenceError', '$name is not defined'), e);
        }
        return binding.value;
      case JsTemplate(:final quasis, :final expressions):
        final out = StringBuffer(quasis.first);
        for (final (i, expr) in expressions.indexed) {
          out
            ..write(jsToString(await eval(expr, scope)))
            ..write(quasis[i + 1]);
        }
        return out.toString();
      case JsRegexLiteral(:final pattern, :final flags):
        try {
          return JsRegExp(pattern, flags);
        } on FormatException catch (error) {
          _fail(jsError('SyntaxError', error.message), e);
        }
      case JsThis():
        return _thisOf(scope);
      case JsArrayLiteral(:final elements):
        final list = <Object?>[];
        for (final element in elements) {
          if (element == null) {
            list.add(jsUndefined);
          } else if (element is JsSpread) {
            list.addAll(await iterate(await eval(element.argument, scope)));
          } else {
            list.add(await eval(element, scope));
          }
        }
        return list;
      case JsObjectLiteral(:final properties):
        final map = <String, Object?>{};
        for (final p in properties) {
          if (p.spread) {
            final source = await eval(p.value!, scope);
            if (source is Map) {
              for (final entry in source.entries) {
                map['${entry.key}'] = entry.value;
              }
            } else if (source is List) {
              for (final (i, v) in source.indexed) {
                map['$i'] = v;
              }
            }
            continue;
          }
          final key = p.key ?? jsPropertyKey(await eval(p.computed!, scope));
          final value = p.value!;
          map[key] = value is JsFunction
              ? JsClosure(value, scope, _source, null)
              : await eval(value, scope);
        }
        return map;
      case JsFunction():
        return _closure(e, scope);
      case JsUnary():
        return _unary(e, scope);
      case JsUpdate(:final operator, :final prefix, :final argument):
        final old = jsToNumber(await eval(argument, scope));
        final updated = normalizeNumber(operator == '++' ? old + 1 : old - 1);
        await _assignTo(argument, updated, scope);
        return prefix ? updated : old;
      case JsBinary(:final operator, :final left, :final right):
        final a = await eval(left, scope);
        final b = await eval(right, scope);
        _at = e.start;
        return binaryOperator(operator, a, b);
      case JsLogical(:final operator, :final left, :final right):
        final a = await eval(left, scope);
        return switch (operator) {
          '&&' => jsTruthy(a) ? eval(right, scope) : a,
          '||' => jsTruthy(a) ? a : eval(right, scope),
          _ => _nullish(a) ? eval(right, scope) : a,
        };
      case JsAssign():
        return _assign(e, scope);
      case JsConditional(:final test, :final then, :final otherwise):
        return jsTruthy(await eval(test, scope))
            ? eval(then, scope)
            : eval(otherwise, scope);
      case JsCall():
        return _call(e, scope);
      case JsNew(:final callee, :final arguments):
        final constructor = await eval(callee, scope);
        final args = await _arguments(arguments, scope);
        _at = e.start;
        return construct(constructor, args, _text(callee));
      case JsMember(:final object, :final optional):
        final target = await eval(object, scope);
        if (optional && _nullish(target)) throw const _ShortCircuit();
        final key = await _key(e, scope);
        _at = e.start;
        return getProperty(target, key);
      case JsOptionalChain(:final expression):
        try {
          return await eval(expression, scope);
        } on _ShortCircuit {
          return jsUndefined;
        }
      case JsSequence(:final expressions):
        Object? last = jsUndefined;
        for (final expr in expressions) {
          last = await eval(expr, scope);
        }
        return last;
      case JsSpread():
        _fail(jsError('SyntaxError', 'Unexpected ...'), e);
      case JsAwait(:final argument):
        return eval(argument, scope);
    }
  }

  String _text(JsNode node) {
    final text = _source.substring(
      node.start.clamp(0, _source.length),
      node.end.clamp(0, _source.length),
    );
    return text.length > 60 ? '${text.substring(0, 57)}…' : text;
  }

  Future<Object> _key(JsMember member, JsScope scope) async => member.computed
      ? jsPropertyKeyOf(await eval(member.property as JsExpr, scope))
      : member.property;

  Future<Object?> _unary(JsUnary e, JsScope scope) async {
    final operator = e.operator;
    if (operator == 'typeof') {
      final argument = e.argument;
      // typeof of an undeclared name is "undefined", not an error.
      if (argument is JsIdentifier && scope._lookup(argument.name) == null) {
        return 'undefined';
      }
      return jsTypeOf(await eval(argument, scope));
    }
    if (operator == 'delete') {
      final argument = e.argument;
      if (argument is! JsMember) return true;
      final object = await eval(argument.object, scope);
      final key = await _key(argument, scope);
      if (object is Map) {
        object.remove(jsPropertyKey(key));
      } else if (object is List) {
        final index = _index(key);
        if (index != null && index < object.length) object[index] = jsUndefined;
      } else if (object is JsCallable) {
        object.props.remove(jsPropertyKey(key));
      }
      return true;
    }
    final value = await eval(e.argument, scope);
    return switch (operator) {
      '!' => !jsTruthy(value),
      '-' => normalizeNumber(-jsToNumber(value)),
      '+' => jsToNumber(value),
      '~' => ~_toInt32(value),
      'void' => jsUndefined,
      _ => throw StateError(operator),
    };
  }

  Future<void> _assignTo(JsExpr target, Object? value, JsScope scope) async {
    switch (target) {
      case JsIdentifier(:final name):
        assignVariable(scope, name, value);
      case final JsMember member:
        final object = await eval(member.object, scope);
        setProperty(object, await _key(member, scope), value);
      default:
        _fail(jsError('SyntaxError', 'Invalid assignment target'), target);
    }
  }

  Future<Object?> _assign(JsAssign e, JsScope scope) async {
    final operator = e.operator;
    final target = e.target;
    if (operator == '=') {
      final value = await eval(e.value, scope);
      await bind(target, value, scope);
      return value;
    }
    // Compound: read the target once, then write it.
    Object? object;
    Object? key;
    Object? old;
    switch (target) {
      case JsNamePattern(:final name):
        final binding = scope._lookup(name);
        if (binding == null) {
          _fail(jsError('ReferenceError', '$name is not defined'), e);
        }
        old = binding.value;
      case JsMemberPattern(:final member):
        object = await eval(member.object, scope);
        key = await _key(member, scope);
        old = await getProperty(object, key);
      default:
        _fail(jsError('SyntaxError', 'Invalid assignment target'), e);
    }
    final Object? value;
    switch (operator) {
      case '&&=' when !jsTruthy(old):
      case '||=' when jsTruthy(old):
      case '??=' when !_nullish(old):
        return old;
      case '&&=' || '||=' || '??=':
        value = await eval(e.value, scope);
      default:
        final right = await eval(e.value, scope);
        _at = e.start;
        value = binaryOperator(
          operator.substring(0, operator.length - 1),
          old,
          right,
        );
    }
    switch (target) {
      case JsNamePattern(:final name):
        assignVariable(scope, name, value);
      default:
        setProperty(object, key, value);
    }
    return value;
  }

  Future<List<Object?>> _arguments(List<JsExpr> args, JsScope scope) async {
    final out = <Object?>[];
    for (final arg in args) {
      if (arg is JsSpread) {
        out.addAll(await iterate(await eval(arg.argument, scope)));
      } else {
        out.add(await eval(arg, scope));
      }
    }
    return out;
  }

  Future<Object?> _call(JsCall e, JsScope scope) async {
    final callee = e.callee;
    Object? self = jsUndefined;
    final Object? function;
    if (callee is JsMember) {
      self = await eval(callee.object, scope);
      if (callee.optional && _nullish(self)) throw const _ShortCircuit();
      final key = await _key(callee, scope);
      _at = callee.start;
      function = await getProperty(self, key);
    } else {
      function = await eval(callee, scope);
    }
    if (e.optional && _nullish(function)) throw const _ShortCircuit();
    final args = await _arguments(e.arguments, scope);
    _at = e.start;
    if (function is! JsCallable) {
      _fail(jsTypeError('${_text(callee)} is not a function'), e);
    }
    try {
      return await call(function, self, args);
    } on JsThrow catch (error) {
      error.offset ??= e.start;
      rethrow;
    }
  }

  /// Calls [function] with `this` = [self].
  Future<Object?> call(
    Object? function,
    Object? self,
    List<Object?> args,
  ) async {
    if (_tick() case final pause?) await pause;
    switch (function) {
      case JsNativeFunction(:final impl):
        return await impl(this, self, args);
      case JsBoundFunction(:final target, self: final bound, args: final pre):
        return call(target, bound, [...pre, ...args]);
      case final JsClosure closure:
        return _callClosure(closure, self, args);
      default:
        throw jsTypeError('${jsInspect(function)} is not a function');
    }
  }

  Future<Object?> _callClosure(
    JsClosure closure,
    Object? self,
    List<Object?> args,
  ) async {
    if (_depth >= maxDepth) {
      throw jsRangeError('Maximum call stack size exceeded');
    }
    _depth++;
    final savedSource = _source;
    _source = closure.source;
    try {
      final node = closure.node;
      final scope = JsScope(
        closure.scope,
        function: !node.arrow,
        thisValue: node.arrow ? closure.thisValue : self,
      );
      if (!node.arrow) {
        scope.declare('arguments', List<Object?>.of(args));
        // A named function expression sees its own name.
        if (node.name case final name?) scope.declare(name, closure);
      }
      for (final (i, param) in node.params.indexed) {
        if (param is JsRestPattern) {
          await bind(
            param.target,
            i < args.length ? args.sublist(i) : <Object?>[],
            scope,
            declare: 'let',
          );
          break;
        }
        await bind(
          param,
          i < args.length ? args[i] : jsUndefined,
          scope,
          declare: 'let',
        );
      }
      final body = node.body;
      if (body is JsExpr) return await eval(body, scope);
      final completion = await _block((body as JsBlock).body, scope);
      if (completion?.flow == _Flow.returning) return completion!.value;
      return jsUndefined;
    } finally {
      _depth--;
      _source = savedSource;
    }
  }

  /// `new constructor(…args)`.
  Future<Object?> construct(
    Object? constructor,
    List<Object?> args, [
    String? what,
  ]) async {
    switch (constructor) {
      case JsNativeFunction(:final construct, :final impl):
        return await (construct ?? impl)(this, jsUndefined, args);
      case JsClosure(:final node) when !node.arrow:
        final instance = <String, Object?>{};
        _constructedBy[instance] = constructor;
        final result = await call(constructor, instance, args);
        return result is Map || result is List || result is JsCallable
            ? result
            : instance;
      default:
        throw jsTypeError(
          '${what ?? jsInspect(constructor)} is not a '
          'constructor',
        );
    }
  }

  static final _constructedBy = Expando<JsClosure>('constructor');

  /// The items `for…of`, spreading and array destructuring go through.
  Future<List<Object?>> iterate(Object? value) async {
    switch (value) {
      case final List<Object?> list:
        return list;
      case final String text:
        return text.runes.map(String.fromCharCode).toList();
      case final JsHostObject host:
        if (host.iterate(this) case final items?) return items;
    }
    throw jsTypeError('${jsInspect(value)} is not iterable');
  }

  // -------------------------------------------------------------------------
  // Properties

  FutureOr<Object?> getProperty(Object? target, Object key) {
    if (_nullish(target)) {
      throw jsTypeError(
        'Cannot read properties of ${jsToString(target)} '
        "(reading '${jsPropertyKey(key)}')",
      );
    }
    if (target is List) {
      final index = _index(key);
      if (index != null) {
        return index < target.length ? target[index] : jsUndefined;
      }
    } else if (target is String) {
      final index = _index(key);
      if (index != null) {
        return index < target.length ? target[index] : jsUndefined;
      }
    }
    final name = jsPropertyKey(key);
    if (target is Map) {
      if (target.containsKey(name)) return target[name];
    } else if (target is JsHostObject) {
      return target.getProperty(this, name);
    } else if (target is JsCallable && target.props.containsKey(name)) {
      return target.props[name];
    }
    return builtinProperty(this, target!, name);
  }

  void setProperty(Object? target, Object? key, Object? value) {
    if (_nullish(target)) {
      throw jsTypeError(
        'Cannot set properties of ${jsToString(target)} '
        "(setting '${jsPropertyKey(key)}')",
      );
    }
    switch (target) {
      case final Map<Object?, Object?> map:
        map[jsPropertyKey(key)] = value;
      case final List<Object?> list:
        final index = _index(key);
        if (index != null) {
          while (list.length <= index) {
            list.add(jsUndefined);
          }
          list[index] = value;
        } else if (jsPropertyKey(key) == 'length') {
          final length = jsToNumber(value).toInt();
          if (length < list.length) {
            list.length = length;
          } else {
            while (list.length < length) {
              list.add(jsUndefined);
            }
          }
        }
      case final JsCallable function:
        function.props[jsPropertyKey(key)] = value;
      case final JsHostObject host:
        host.setProperty(jsPropertyKey(key), value);
      case final JsRegExp regex when jsPropertyKey(key) == 'lastIndex':
        regex.lastIndex = jsToNumber(value).toInt();
      default:
        // Primitives ignore property writes, as in sloppy mode.
        break;
    }
  }

  static int? _index(Object? key) {
    if (key is int) return key >= 0 ? key : null;
    if (key is double) {
      return key >= 0 && key == key.truncateToDouble() ? key.toInt() : null;
    }
    if (key is String && key.isNotEmpty && key.length < 16) {
      final n = int.tryParse(key);
      if (n != null && n >= 0 && '$n' == key) return n;
    }
    return null;
  }

  /// [JsClosure]-made objects remember their constructor, for instanceof.
  bool instanceOf(Object? value, Object? constructor) {
    switch (constructor) {
      case JsNativeFunction(:final hasInstance?):
        return hasInstance(value);
      case final JsClosure closure:
        return value != null && identical(_constructedBy[value], closure);
      case JsCallable():
        return false;
      default:
        throw jsTypeError("Right-hand side of 'instanceof' is not callable");
    }
  }

  // -------------------------------------------------------------------------
  // Operators

  Object? binaryOperator(String op, Object? a, Object? b) {
    switch (op) {
      case '+':
        final pa = jsToPrimitive(a);
        final pb = jsToPrimitive(b);
        if (pa is String || pb is String) {
          return '${jsToString(pa)}${jsToString(pb)}';
        }
        return _arithmetic('+', jsToNumber(pa), jsToNumber(pb));
      case '-' || '*' || '/' || '%' || '**':
        return _arithmetic(op, jsToNumber(a), jsToNumber(b));
      case '==':
        return jsLooseEquals(a, b);
      case '!=':
        return !jsLooseEquals(a, b);
      case '===':
        return jsStrictEquals(a, b);
      case '!==':
        return !jsStrictEquals(a, b);
      case '<' || '>' || '<=' || '>=':
        return _compare(op, a, b);
      case '&':
        return _toInt32(a) & _toInt32(b);
      case '|':
        return (_toInt32(a) | _toInt32(b)).toSigned(32);
      case '^':
        return (_toInt32(a) ^ _toInt32(b)).toSigned(32);
      case '<<':
        return (_toInt32(a) << (_toInt32(b) & 31)).toSigned(32);
      case '>>':
        return _toInt32(a) >> (_toInt32(b) & 31);
      case '>>>':
        return (_toInt32(a) & 0xFFFFFFFF) >> (_toInt32(b) & 31);
      case 'instanceof':
        return instanceOf(a, b);
      case 'in':
        final key = jsPropertyKey(a);
        return switch (b) {
          final Map<Object?, Object?> map => map.containsKey(key),
          final List<Object?> list =>
            key == 'length' || (_index(key) ?? list.length) < list.length,
          final JsCallable f => f.props.containsKey(key),
          _ => throw jsTypeError(
            "Cannot use 'in' to search for '$key' in ${jsToString(b)}",
          ),
        };
    }
    throw StateError('Unknown operator $op');
  }

  static num _arithmetic(String op, num a, num b) {
    if (a is int && b is int) {
      switch (op) {
        case '+' || '-' || '*':
          final exact = switch (op) {
            '+' => a.toDouble() + b,
            '-' => a.toDouble() - b,
            _ => a.toDouble() * b,
          };
          if (exact.abs() > _maxSafe) return exact;
          return switch (op) {
            '+' => a + b,
            '-' => a - b,
            _ => a * b,
          };
        case '%':
          if (b == 0) return double.nan;
          return a.remainder(b);
      }
    }
    final result = switch (op) {
      '+' => a + b,
      '-' => a - b,
      '*' => a * b,
      '/' => a / b,
      '%' => b == 0 ? double.nan : a.remainder(b),
      '**' => math.pow(a.toDouble(), b),
      _ => throw StateError(op),
    };
    return normalizeNumber(result);
  }

  static bool _compare(String op, Object? a, Object? b) {
    final pa = jsToPrimitive(a, number: true);
    final pb = jsToPrimitive(b, number: true);
    if (pa is String && pb is String) {
      final c = pa.compareTo(pb);
      return switch (op) {
        '<' => c < 0,
        '>' => c > 0,
        '<=' => c <= 0,
        _ => c >= 0,
      };
    }
    final x = jsToNumber(pa);
    final y = jsToNumber(pb);
    if (x.isNaN || y.isNaN) return false;
    return switch (op) {
      '<' => x < y,
      '>' => x > y,
      '<=' => x <= y,
      _ => x >= y,
    };
  }

  static int _toInt32(Object? value) {
    final n = jsToNumber(value);
    if (!n.isFinite) return 0;
    return (n.truncate() & 0xFFFFFFFF).toSigned(32);
  }
}

const _maxSafe = 9007199254740991;

/// Integral doubles become ints, as JavaScript has one number type and
/// mongosh sends integral numbers as int32.
num normalizeNumber(num value) {
  if (value is double &&
      value.isFinite &&
      value == value.truncateToDouble() &&
      value.abs() <= _maxSafe &&
      !(value == 0 && value.isNegative)) {
    return value.toInt();
  }
  return value;
}

bool jsTruthy(Object? value) => switch (value) {
  null || false || '' => false,
  num() => value != 0 && !value.isNaN,
  _ when identical(value, jsUndefined) => false,
  _ => true,
};

String jsTypeOf(Object? value) => switch (value) {
  null => 'object',
  bool() => 'boolean',
  num() => 'number',
  String() => 'string',
  JsCallable() => 'function',
  _ when identical(value, jsUndefined) => 'undefined',
  _ => 'object',
};

bool jsStrictEquals(Object? a, Object? b) {
  if (a is num && b is num) return a == b;
  if (a is String && b is String) return a == b;
  if (a is bool && b is bool) return a == b;
  return identical(a, b);
}

bool jsLooseEquals(Object? a, Object? b) {
  if (_nullish(a) || _nullish(b)) return _nullish(a) && _nullish(b);
  if (a is num && b is String || a is String && b is num) {
    return jsToNumber(a) == jsToNumber(b);
  }
  if (a is bool) return jsLooseEquals(jsToNumber(a), b);
  if (b is bool) return jsLooseEquals(a, jsToNumber(b));
  final aObject = a is! num && a is! String;
  final bObject = b is! num && b is! String;
  if (aObject && !bObject) return jsLooseEquals(jsToPrimitive(a), b);
  if (bObject && !aObject) return jsLooseEquals(a, jsToPrimitive(b));
  return jsStrictEquals(a, b);
}

/// A primitive (number or string) for an object, as `+`, `<` and `==` use.
Object? jsToPrimitive(Object? value, {bool number = false}) => switch (value) {
  null || bool() || num() || String() => value,
  _ when identical(value, jsUndefined) => value,
  JsDate(:final time) => number ? time : jsToString(value),
  Int64() => number ? value.toInt() : value.toString(),
  Decimal() => number ? value.toDouble() : value.toString(),
  _ => jsToString(value),
};

num jsToNumber(Object? value) => switch (value) {
  num() => value,
  null || false => 0,
  true => 1,
  String() => _parseNumber(value),
  JsDate(:final time) => time,
  Int64() => value.toInt(),
  Decimal() => normalizeNumber(value.toDouble()),
  List() =>
    value.isEmpty
        ? 0
        : value.length == 1
        ? jsToNumber(value.first)
        : double.nan,
  _ => double.nan,
};

num _parseNumber(String text) {
  final t = text.trim();
  if (t.isEmpty) return 0;
  if (RegExp(r'^[-+]?0[xX][0-9a-fA-F]+$').hasMatch(t)) {
    final negative = t.startsWith('-');
    final digits = t.substring(t.indexOf(RegExp('[xX]')) + 1);
    final n = int.parse(digits, radix: 16);
    return negative ? -n : n;
  }
  if (t == 'Infinity' || t == '+Infinity') return double.infinity;
  if (t == '-Infinity') return double.negativeInfinity;
  if (!RegExp(r'^[-+]?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?$').hasMatch(t)) {
    return double.nan;
  }
  return normalizeNumber(double.parse(t));
}

/// A property key as a string: `1` → `'1'`.
String jsPropertyKey(Object? key) => key is String ? key : jsToString(key);

/// Like [jsPropertyKey] but keeps integers, for fast array indexing.
Object jsPropertyKeyOf(Object? key) => key is int ? key : jsPropertyKey(key);

String jsNumberToString(num value) {
  if (value is int) return '$value';
  if (value.isNaN) return 'NaN';
  if (value.isInfinite) return value.isNegative ? '-Infinity' : 'Infinity';
  if (value == value.truncateToDouble() && value.abs() < 1e21) {
    return value.toStringAsFixed(0);
  }
  return value.toString();
}

/// JavaScript's `String(value)`.
String jsToString(Object? value) => switch (value) {
  null => 'null',
  String() => value,
  bool() => '$value',
  num() => jsNumberToString(value),
  List() => value.map((v) => _nullish(v) ? '' : jsToString(v)).join(','),
  Map() when jsErrorName(value) != null =>
    '${value['name']}${value['message'] == '' ? '' : ': ${value['message']}'}',
  Map() => '[object Object]',
  JsDate() => value.valid ? _dateString(value.utc) : 'Invalid Date',
  JsRegExp() => '$value',
  ObjectId() => value.oid,
  JsCallable() =>
    value is JsClosure
        ? value.code
        : 'function ${value.name}() { [native code] }',
  _ when identical(value, jsUndefined) => 'undefined',
  _ => '$value',
};

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec', //
];

/// `Thu Nov 26 2026 13:00:00 GMT+0000 (UTC)`; dates are shown in UTC.
String _dateString(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${_days[d.weekday - 1]} ${_months[d.month - 1]} ${two(d.day)} '
      '${d.year} ${two(d.hour)}:${two(d.minute)}:${two(d.second)} '
      'GMT+0000 (Coordinated Universal Time)';
}

/// Short mongosh-like text for a value in messages and `print`.
String jsInspect(Object? value, {int depth = 0}) {
  if (depth > 4) return '…';
  return switch (value) {
    String() when depth > 0 => "'${value.replaceAll("'", r"\'")}'",
    String() => value,
    List() =>
      '[ ${value.map((v) => jsInspect(v, depth: depth + 1)).join(', ')} ]',
    Map() when jsErrorName(value) != null => jsToString(value),
    Map() when value.isEmpty => '{}',
    Map() =>
      '{ ${value.entries.map((e) => '${_key(e.key)}: ${jsInspect(e.value, depth: depth + 1)}').join(', ')} }',
    JsDate() => value.valid ? 'ISODate("$value")' : 'Invalid Date',
    ObjectId() => "ObjectId('${value.oid}')",
    Int64() => "Long('$value')",
    Decimal() => "Decimal128('$value')",
    JsCallable() => '[Function${value.name.isEmpty ? '' : ': ${value.name}'}]',
    JsHostObject() => '$value',
    _ => jsToString(value),
  };
}

String _key(Object? key) {
  final k = '$key';
  return RegExp(r'^[A-Za-z_$][\w$]*$').hasMatch(k) ? k : "'$k'";
}

/// Converts a value from the driver into script values: dates become
/// [JsDate]s and regexes [JsRegExp]s. Maps and lists are converted in place.
Object? toJs(Object? value) {
  switch (value) {
    case DateTime():
      return JsDate.fromDateTime(value);
    case RegExp():
      return JsRegExp.fromRegExp(value);
    case final Map<Object?, Object?> map:
      for (final key in map.keys.toList()) {
        map[key] = toJs(map[key]);
      }
      return map;
    case final List<Object?> list:
      for (var i = 0; i < list.length; i++) {
        list[i] = toJs(list[i]);
      }
      return list;
    default:
      return value;
  }
}

/// Converts a script value into one the driver can send: copies maps and
/// lists, drops undefined fields, turns dates, regexes and functions into
/// their BSON types. Throws [JsThrow] for values that have none.
Object? toBson(Object? value) {
  switch (value) {
    case null || bool() || String() || int():
      return value;
    case double():
      return value;
    case JsDate():
      if (!value.valid) throw jsTypeError('Invalid Date');
      return value.utc;
    case JsRegExp():
      return RegExp(
        value.source,
        caseSensitive: !value.flags.contains('i'),
        multiLine: value.flags.contains('m'),
        dotAll: value.flags.contains('s'),
      );
    case JsClosure():
      return JsCode(value.code);
    case Map():
      return <String, dynamic>{
        for (final e in value.entries)
          if (!identical(e.value, jsUndefined) && e.value is! JsNativeFunction)
            '${e.key}': toBson(e.value),
      };
    case List():
      return [
        for (final v in value) identical(v, jsUndefined) ? null : toBson(v),
      ];
    case ObjectId() ||
        Int64() ||
        Decimal() ||
        Timestamp() ||
        UuidValue() ||
        BsonBinary() ||
        JsCode() ||
        DbRef():
      return value;
    case _ when identical(value, jsUndefined):
      return null;
    default:
      throw jsTypeError("${jsInspect(value)} can't be sent to the server");
  }
}

/// [jsPosition] for a [JsThrow] in [source].
String jsErrorMessage(JsThrow error, String source) {
  final offset = error.offset;
  return offset == null
      ? error.describe()
      : '${error.describe()} (${jsPosition(source, offset)})';
}
