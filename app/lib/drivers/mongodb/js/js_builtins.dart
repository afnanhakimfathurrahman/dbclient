/// The standard library scripts get: `Math`, `JSON`, `Object`, `Array`,
/// `Number`, `String`, `Date`, `RegExp`, errors, and the methods of
/// arrays, strings, numbers, dates, regexes, functions and BSON values.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:decimal/decimal.dart';
import 'package:fixnum/fixnum.dart';
import 'package:mongo_dart/mongo_dart.dart' show ObjectId, Timestamp;
import 'package:uuid/uuid.dart';

import 'js_interpreter.dart';

JsNativeFunction _fn(String name, JsNativeImpl impl) =>
    JsNativeFunction(name, impl);

Object? _arg(List<Object?> args, int i) =>
    i < args.length ? args[i] : jsUndefined;

bool _undefined(Object? value) => identical(value, jsUndefined);

bool _nullish(Object? value) => value == null || _undefined(value);

int _int(Object? value, [int fallback = 0]) {
  if (_undefined(value)) return fallback;
  final n = jsToNumber(value);
  if (n.isNaN) return 0;
  if (n.isInfinite) return n.isNegative ? -1 << 52 : 1 << 52;
  return n.truncate();
}

/// A start or end index as slice() reads it: negative counts from the end.
int _relative(Object? value, int length, int fallback) {
  if (_undefined(value)) return fallback;
  final n = _int(value);
  return (n < 0 ? length + n : n).clamp(0, length);
}

final _random = math.Random();

/// Defines the standard globals in [js].
void installBuiltins(JsInterpreter js) {
  js
    ..define('undefined', jsUndefined)
    ..define('NaN', double.nan)
    ..define('Infinity', double.infinity)
    ..define('Math', _math)
    ..define('JSON', _json)
    ..define('Object', _object)
    ..define('Array', _array)
    ..define('Number', _number)
    ..define('String', _string)
    ..define('Boolean', _boolean)
    ..define('Date', _date)
    ..define('RegExp', _regExp)
    ..define('parseInt', _parseIntFn)
    ..define('parseFloat', _parseFloatFn)
    ..define('isNaN', _fn('isNaN', (_, _, a) => jsToNumber(_arg(a, 0)).isNaN))
    ..define(
      'isFinite',
      _fn('isFinite', (_, _, a) => jsToNumber(_arg(a, 0)).isFinite),
    );
  for (final name in const [
    'Error',
    'TypeError',
    'RangeError',
    'SyntaxError',
    'ReferenceError',
  ]) {
    js.define(name, _errorConstructor(name));
  }
  js.define('globalThis', <String, Object?>{});
}

JsNativeFunction _errorConstructor(String name) {
  Object? make(JsInterpreter _, Object? _, List<Object?> args) {
    final message = _arg(args, 0);
    return jsErrorObject(name, _undefined(message) ? '' : jsToString(message), {
      if (_arg(args, 1) case final Map<Object?, Object?> options
          when options.containsKey('cause'))
        'cause': options['cause'],
    });
  }

  return JsNativeFunction(
    name,
    make,
    hasInstance: (value) {
      if (value is! Map) return false;
      final kind = jsErrorName(value);
      return kind != null && (name == 'Error' || kind == name);
    },
  );
}

// ---------------------------------------------------------------------------
// Math

num _n(List<Object?> args, int i) => jsToNumber(_arg(args, i));

num _wrap(num value) => normalizeNumber(value);

final _math = <String, Object?>{
  'PI': math.pi,
  'E': math.e,
  'LN2': math.ln2,
  'LN10': math.ln10,
  'LOG2E': math.log2e,
  'LOG10E': math.log10e,
  'SQRT2': math.sqrt2,
  'SQRT1_2': math.sqrt1_2,
  'abs': _fn('abs', (_, _, a) => _n(a, 0).abs()),
  'floor': _fn(
    'floor',
    (_, _, a) => _rounding(_n(a, 0), (x) => x.floorToDouble()),
  ),
  'ceil': _fn(
    'ceil',
    (_, _, a) => _rounding(_n(a, 0), (x) => x.ceilToDouble()),
  ),
  'round': _fn(
    'round',
    (_, _, a) => _rounding(_n(a, 0), (x) => (x + 0.5).floorToDouble()),
  ),
  'trunc': _fn(
    'trunc',
    (_, _, a) => _rounding(_n(a, 0), (x) => x.truncateToDouble()),
  ),
  'sign': _fn('sign', (_, _, a) {
    final x = _n(a, 0);
    return x.isNaN ? double.nan : x.sign.toInt();
  }),
  'sqrt': _fn('sqrt', (_, _, a) => _wrap(math.sqrt(_n(a, 0)))),
  'cbrt': _fn('cbrt', (_, _, a) {
    final x = _n(a, 0).toDouble();
    return _wrap(x.isNegative ? -math.pow(-x, 1 / 3) : math.pow(x, 1 / 3));
  }),
  'pow': _fn(
    'pow',
    (_, _, a) => _wrap(math.pow(_n(a, 0).toDouble(), _n(a, 1))),
  ),
  'exp': _fn('exp', (_, _, a) => _wrap(math.exp(_n(a, 0)))),
  'log': _fn('log', (_, _, a) => _wrap(math.log(_n(a, 0)))),
  'log2': _fn('log2', (_, _, a) => _wrap(math.log(_n(a, 0)) / math.ln2)),
  'log10': _fn('log10', (_, _, a) => _wrap(math.log(_n(a, 0)) / math.ln10)),
  'sin': _fn('sin', (_, _, a) => _wrap(math.sin(_n(a, 0)))),
  'cos': _fn('cos', (_, _, a) => _wrap(math.cos(_n(a, 0)))),
  'tan': _fn('tan', (_, _, a) => _wrap(math.tan(_n(a, 0)))),
  'atan': _fn('atan', (_, _, a) => _wrap(math.atan(_n(a, 0)))),
  'atan2': _fn('atan2', (_, _, a) => _wrap(math.atan2(_n(a, 0), _n(a, 1)))),
  'hypot': _fn('hypot', (_, _, a) {
    var sum = 0.0;
    for (final v in a) {
      final x = jsToNumber(v);
      sum += x * x;
    }
    return _wrap(math.sqrt(sum));
  }),
  'random': _fn('random', (_, _, _) => _random.nextDouble()),
  'min': _fn('min', (_, _, a) => _minMax(a, min: true)),
  'max': _fn('max', (_, _, a) => _minMax(a, min: false)),
};

num _rounding(num x, double Function(double) f) {
  if (x is int) return x;
  if (!x.isFinite) return x;
  return normalizeNumber(f(x.toDouble()));
}

num _minMax(List<Object?> args, {required bool min}) {
  num result = min ? double.infinity : double.negativeInfinity;
  for (final v in args) {
    final x = jsToNumber(v);
    if (x.isNaN) return double.nan;
    if (min ? x < result : x > result) result = x;
  }
  return result;
}

// ---------------------------------------------------------------------------
// JSON

final _json = <String, Object?>{
  'stringify': _fn('stringify', (_, _, a) {
    final value = _arg(a, 0);
    final space = _arg(a, 2);
    final indent = switch (space) {
      final num n when n > 0 => ' ' * n.toInt().clamp(0, 10),
      final String s => s.length > 10 ? s.substring(0, 10) : s,
      _ => '',
    };
    final out = StringBuffer();
    if (!_writeJson(out, value, indent, '')) return jsUndefined;
    return out.toString();
  }),
  'parse': _fn('parse', (_, _, a) {
    try {
      return _fromJson(jsonDecode(jsToString(_arg(a, 0))));
    } on FormatException catch (e) {
      throw jsError('SyntaxError', 'Invalid JSON: ${e.message}');
    }
  }),
};

Object? _fromJson(Object? value) => switch (value) {
  final Map<String, dynamic> map => <String, Object?>{
    for (final e in map.entries) e.key: _fromJson(e.value),
  },
  final List<dynamic> list => <Object?>[for (final v in list) _fromJson(v)],
  final num n => normalizeNumber(n),
  _ => value,
};

/// Writes [value] as JSON; false if it has no JSON form (undefined, a
/// function).
bool _writeJson(StringBuffer out, Object? value, String indent, String at) {
  final inner = '$at$indent';
  final newline = indent.isEmpty ? '' : '\n';
  final colon = indent.isEmpty ? ':' : ': ';
  switch (value) {
    case null:
      out.write('null');
    case bool():
      out.write('$value');
    case num():
      out.write(value.isFinite ? jsNumberToString(value) : 'null');
    case String():
      out.write(jsonEncode(value));
    case JsDate():
      out.write(value.valid ? jsonEncode('$value') : 'null');
    case ObjectId():
      out.write(jsonEncode(value.oid));
    case Int64() || Decimal() || UuidValue():
      out.write(jsonEncode('$value'));
    case JsCallable():
      return false;
    case List():
      if (value.isEmpty) {
        out.write('[]');
        return true;
      }
      out.write('[$newline');
      for (final (i, v) in value.indexed) {
        if (i > 0) out.write(',$newline');
        out.write(inner);
        if (!_writeJson(out, v, indent, inner)) out.write('null');
      }
      out.write('$newline$at]');
    case Map():
      final entries = [
        for (final e in value.entries)
          if (!_undefined(e.value) && e.value is! JsCallable) e,
      ];
      if (entries.isEmpty) {
        out.write('{}');
        return true;
      }
      out.write('{$newline');
      for (final (i, e) in entries.indexed) {
        if (i > 0) out.write(',$newline');
        out
          ..write(inner)
          ..write(jsonEncode('${e.key}'))
          ..write(colon);
        _writeJson(out, e.value, indent, inner);
      }
      out.write('$newline$at}');
    case _ when _undefined(value):
      return false;
    default:
      out.write('{}');
  }
  return true;
}

// ---------------------------------------------------------------------------
// Object, Array, Number, String, Boolean

Map<Object?, Object?> _map(Object? value, String what) {
  if (value is Map<Object?, Object?>) return value;
  if (_nullish(value)) {
    throw jsTypeError('Cannot convert ${jsToString(value)} to object');
  }
  return <String, Object?>{
    if (value is List)
      for (final (i, v) in value.indexed) '$i': v,
    if (value is String)
      for (var i = 0; i < value.length; i++) '$i': value[i],
  };
}

final _object = JsNativeFunction(
  'Object',
  (_, _, a) => _nullish(_arg(a, 0)) ? <String, Object?>{} : _arg(a, 0),
  hasInstance: (v) =>
      v != null && !_undefined(v) && v is! num && v is! String && v is! bool,
  properties: {
    'keys': _fn(
      'keys',
      (_, _, a) => <Object?>[
        for (final k in _map(_arg(a, 0), 'keys').keys) '$k',
      ],
    ),
    'values': _fn(
      'values',
      (_, _, a) => <Object?>[..._map(_arg(a, 0), 'values').values],
    ),
    'entries': _fn(
      'entries',
      (_, _, a) => <Object?>[
        for (final e in _map(_arg(a, 0), 'entries').entries)
          <Object?>['${e.key}', e.value],
      ],
    ),
    'fromEntries': _fn('fromEntries', (js, _, a) async {
      final out = <String, Object?>{};
      for (final entry in await js.iterate(_arg(a, 0))) {
        final pair = await js.iterate(entry);
        out[jsPropertyKey(pair.isEmpty ? jsUndefined : pair[0])] =
            pair.length > 1 ? pair[1] : jsUndefined;
      }
      return out;
    }),
    'assign': _fn('assign', (_, _, a) {
      final target = _map(_arg(a, 0), 'assign');
      for (final source in a.skip(1)) {
        if (_nullish(source)) continue;
        for (final e in _map(source, 'assign').entries) {
          target['${e.key}'] = e.value;
        }
      }
      return target;
    }),
    'freeze': _fn('freeze', (_, _, a) => _arg(a, 0)),
    'create': _fn('create', (_, _, a) => <String, Object?>{}),
    'getOwnPropertyNames': _fn(
      'getOwnPropertyNames',
      (_, _, a) => <Object?>[
        for (final k in _map(_arg(a, 0), 'keys').keys) '$k',
      ],
    ),
    'hasOwn': _fn(
      'hasOwn',
      (_, _, a) =>
          _map(_arg(a, 0), 'hasOwn').containsKey(jsPropertyKey(_arg(a, 1))),
    ),
  },
);

final _array = JsNativeFunction(
  'Array',
  (_, _, a) {
    if (a.length == 1 && a.first is num) {
      return List<Object?>.filled(_int(a.first), jsUndefined, growable: true);
    }
    return <Object?>[...a];
  },
  hasInstance: (v) => v is List,
  properties: {
    'isArray': _fn('isArray', (_, _, a) => _arg(a, 0) is List),
    'of': _fn('of', (_, _, a) => <Object?>[...a]),
    'from': _fn('from', (js, _, a) async {
      final source = _arg(a, 0);
      final mapper = _arg(a, 1);
      final List<Object?> items;
      if (source is Map && source.containsKey('length')) {
        items = List<Object?>.filled(
          _int(source['length']),
          jsUndefined,
          growable: true,
        );
        for (var i = 0; i < items.length; i++) {
          if (source.containsKey('$i')) items[i] = source['$i'];
        }
      } else {
        items = List<Object?>.of(await js.iterate(source));
      }
      if (mapper is JsCallable) {
        for (var i = 0; i < items.length; i++) {
          items[i] = await js.call(mapper, jsUndefined, [items[i], i]);
        }
      }
      return items;
    }),
  },
);

final _number = JsNativeFunction(
  'Number',
  (_, _, a) => a.isEmpty ? 0 : jsToNumber(a.first),
  hasInstance: (_) => false,
  properties: {
    'MAX_SAFE_INTEGER': 9007199254740991,
    'MIN_SAFE_INTEGER': -9007199254740991,
    'EPSILON': math.pow(2, -52).toDouble(),
    'MAX_VALUE': double.maxFinite,
    'MIN_VALUE': double.minPositive,
    'POSITIVE_INFINITY': double.infinity,
    'NEGATIVE_INFINITY': double.negativeInfinity,
    'NaN': double.nan,
    'isInteger': _fn('isInteger', (_, _, a) {
      final v = _arg(a, 0);
      return v is int || v is double && v.isFinite && v == v.truncateToDouble();
    }),
    'isSafeInteger': _fn('isSafeInteger', (_, _, a) {
      final v = _arg(a, 0);
      return v is int && v.abs() <= 9007199254740991;
    }),
    'isFinite': _fn('isFinite', (_, _, a) {
      final v = _arg(a, 0);
      return v is num && v.isFinite;
    }),
    'isNaN': _fn('isNaN', (_, _, a) {
      final v = _arg(a, 0);
      return v is double && v.isNaN;
    }),
    'parseFloat': _parseFloatFn,
    'parseInt': _parseIntFn,
  },
);

final _parseFloatFn = _fn('parseFloat', (_, _, a) {
  final text = jsToString(_arg(a, 0)).trimLeft();
  final match = RegExp(r'^[-+]?(Infinity|(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?)')
      .firstMatch(text);
  if (match == null) return double.nan;
  final raw = match.group(0)!;
  if (raw.endsWith('Infinity')) {
    return raw.startsWith('-') ? double.negativeInfinity : double.infinity;
  }
  return normalizeNumber(double.parse(raw));
});

final _parseIntFn = _fn('parseInt', (_, _, a) {
  var text = jsToString(_arg(a, 0)).trim();
  var radix = _int(_arg(a, 1));
  var negative = false;
  if (text.startsWith('-') || text.startsWith('+')) {
    negative = text.startsWith('-');
    text = text.substring(1);
  }
  if ((radix == 0 || radix == 16) &&
      (text.startsWith('0x') || text.startsWith('0X'))) {
    text = text.substring(2);
    radix = 16;
  }
  if (radix == 0) radix = 10;
  if (radix < 2 || radix > 36) return double.nan;
  const digits = '0123456789abcdefghijklmnopqrstuvwxyz';
  var end = 0;
  while (end < text.length) {
    final d = digits.indexOf(text[end].toLowerCase());
    if (d < 0 || d >= radix) break;
    end++;
  }
  if (end == 0) return double.nan;
  final value = BigInt.parse(text.substring(0, end), radix: radix);
  final n = value.bitLength <= 53 ? value.toInt() : value.toDouble();
  return negative ? -n : n;
});

final _string = JsNativeFunction(
  'String',
  (_, _, a) => a.isEmpty ? '' : jsToString(a.first),
  hasInstance: (_) => false,
  properties: {
    'fromCharCode': _fn(
      'fromCharCode',
      (_, _, a) => String.fromCharCodes([for (final c in a) _int(c) & 0xFFFF]),
    ),
  },
);

final _boolean = JsNativeFunction(
  'Boolean',
  (_, _, a) => jsTruthy(_arg(a, 0)),
  hasInstance: (_) => false,
);

// ---------------------------------------------------------------------------
// Date

/// Milliseconds for a date string, as `new Date(text)` reads it: an ISO
/// date-time without a zone is local time, a date alone is UTC.
num parseJsDate(String text, {bool utcByDefault = false}) {
  final t = text.trim();
  final parsed = DateTime.tryParse(t);
  if (parsed == null) return double.nan;
  final zoned = parsed.isUtc || RegExp(r'[+-]\d\d:?\d\d$').hasMatch(t);
  final dateOnly = RegExp(r'^[-+]?\d{4,6}-\d\d-\d\d$').hasMatch(t);
  if (zoned) return parsed.millisecondsSinceEpoch;
  if (dateOnly || utcByDefault) {
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    ).millisecondsSinceEpoch;
  }
  return parsed.millisecondsSinceEpoch;
}

num _dateFromParts(List<Object?> a, {required bool utc}) {
  final parts = [for (final v in a.take(7)) jsToNumber(v)];
  if (parts.any((p) => !p.isFinite)) return double.nan;
  int at(int i, int fallback) => i < parts.length ? parts[i].toInt() : fallback;
  var year = at(0, 1970);
  if (year >= 0 && year <= 99) year += 1900;
  final args = (
    year,
    at(1, 0) + 1,
    at(2, 1),
    at(3, 0),
    at(4, 0),
    at(5, 0),
    at(6, 0),
  );
  final date = utc
      ? DateTime.utc(
          args.$1,
          args.$2,
          args.$3,
          args.$4,
          args.$5,
          args.$6,
          args.$7,
        )
      : DateTime(args.$1, args.$2, args.$3, args.$4, args.$5, args.$6, args.$7);
  return date.millisecondsSinceEpoch;
}

/// `new Date(…)`'s arguments as milliseconds.
num jsDateTime(List<Object?> a) {
  if (a.isEmpty) return DateTime.now().millisecondsSinceEpoch;
  if (a.length == 1) {
    final v = a.first;
    return switch (v) {
      JsDate(:final time) => time,
      String() => parseJsDate(v),
      DateTime() => v.millisecondsSinceEpoch,
      _ => _timeClip(jsToNumber(v)),
    };
  }
  return _dateFromParts(a, utc: false);
}

num _timeClip(num ms) =>
    !ms.isFinite || ms.abs() > 8.64e15 ? double.nan : ms.truncate();

final _date = JsNativeFunction(
  'Date',
  // Date() called without new gives a string.
  (_, _, a) => jsToString(JsDate(DateTime.now().millisecondsSinceEpoch)),
  construct: (_, _, a) => JsDate(jsDateTime(a)),
  hasInstance: (v) => v is JsDate,
  properties: {
    'now': _fn('now', (_, _, _) => DateTime.now().millisecondsSinceEpoch),
    'parse': _fn('parse', (_, _, a) => parseJsDate(jsToString(_arg(a, 0)))),
    'UTC': _fn('UTC', (_, _, a) => _dateFromParts(a, utc: true)),
  },
);

final _regExp = JsNativeFunction(
  'RegExp',
  (_, _, a) => _makeRegExp(a),
  hasInstance: (v) => v is JsRegExp,
);

JsRegExp _makeRegExp(List<Object?> a) {
  final pattern = _arg(a, 0);
  final flags = _undefined(_arg(a, 1)) ? null : jsToString(_arg(a, 1));
  try {
    if (pattern is JsRegExp) {
      return JsRegExp(pattern.source, flags ?? pattern.flags);
    }
    return JsRegExp(
      _undefined(pattern) ? '(?:)' : jsToString(pattern),
      flags ?? '',
    );
  } on FormatException catch (e) {
    throw jsError('SyntaxError', 'Invalid regular expression: ${e.message}');
  }
}

// ---------------------------------------------------------------------------
// Methods of values

/// [target]'s property [name] that isn't an own property: methods of
/// arrays, strings, numbers…, or [jsUndefined].
Object? builtinProperty(JsInterpreter js, Object target, String name) {
  switch (target) {
    case List():
      if (name == 'length') return target.length;
      return _arrayMethods[name] ?? _objectMethods[name] ?? jsUndefined;
    case String():
      if (name == 'length') return target.length;
      return _stringMethods[name] ?? jsUndefined;
    case num():
      return _numberMethods[name] ?? jsUndefined;
    case bool():
      return name == 'toString' || name == 'valueOf'
          ? _numberMethods[name]
          : jsUndefined;
    case JsDate():
      return _dateMethods[name] ?? jsUndefined;
    case JsRegExp():
      return switch (name) {
        'source' => target.source,
        'flags' => target.flags,
        'global' => target.global,
        'ignoreCase' => target.flags.contains('i'),
        'multiline' => target.flags.contains('m'),
        'lastIndex' => target.lastIndex,
        _ => _regExpMethods[name] ?? jsUndefined,
      };
    case JsCallable():
      return switch (name) {
        'name' => target.name,
        'length' => target is JsClosure ? target.node.params.length : 0,
        _ => _functionMethods[name] ?? jsUndefined,
      };
    case ObjectId():
      return switch (name) {
        'str' => target.oid,
        _ => _objectIdMethods[name] ?? _objectMethods[name] ?? jsUndefined,
      };
    case Int64() || Decimal() || UuidValue() || Timestamp():
      return _bsonMethods[name] ?? jsUndefined;
    case Map():
      return _objectMethods[name] ?? jsUndefined;
    default:
      return _objectMethods[name] ?? jsUndefined;
  }
}

List<Object?> _list(Object? self) =>
    self is List<Object?> ? self : throw jsTypeError('Not an array');

String _str(Object? self) => self is String ? self : jsToString(self);

Future<Object?> _callback(
  JsInterpreter js,
  Object? fn,
  List<Object?> args,
  Object? self,
) {
  if (fn is! JsCallable) {
    throw jsTypeError('${jsInspect(fn)} is not a function');
  }
  return js.call(fn, self, args);
}

final _objectMethods = <String, JsNativeFunction>{
  'hasOwnProperty': _fn(
    'hasOwnProperty',
    (_, self, a) => self is Map && self.containsKey(jsPropertyKey(_arg(a, 0))),
  ),
  'toString': _fn('toString', (_, self, _) => jsToString(self)),
  'valueOf': _fn('valueOf', (_, self, _) => self),
};

final _arrayMethods = <String, JsNativeFunction>{
  'push': _fn('push', (_, self, a) {
    final list = _list(self)..addAll(a);
    return list.length;
  }),
  'pop': _fn('pop', (_, self, _) {
    final list = _list(self);
    return list.isEmpty ? jsUndefined : list.removeLast();
  }),
  'shift': _fn('shift', (_, self, _) {
    final list = _list(self);
    return list.isEmpty ? jsUndefined : list.removeAt(0);
  }),
  'unshift': _fn('unshift', (_, self, a) {
    final list = _list(self)..insertAll(0, a);
    return list.length;
  }),
  'slice': _fn('slice', (_, self, a) {
    final list = _list(self);
    final start = _relative(_arg(a, 0), list.length, 0);
    final end = _relative(_arg(a, 1), list.length, list.length);
    return <Object?>[if (start < end) ...list.sublist(start, end)];
  }),
  'splice': _fn('splice', (_, self, a) {
    final list = _list(self);
    final start = _relative(_arg(a, 0), list.length, 0);
    final count = a.length < 2
        ? list.length - start
        : _int(a[1]).clamp(0, list.length - start);
    final removed = <Object?>[...list.sublist(start, start + count)];
    list.replaceRange(start, start + count, a.skip(2));
    return removed;
  }),
  'concat': _fn('concat', (_, self, a) {
    final out = <Object?>[..._list(self)];
    for (final v in a) {
      if (v is List) {
        out.addAll(v);
      } else {
        out.add(v);
      }
    }
    return out;
  }),
  'join': _fn('join', (_, self, a) {
    final separator = _undefined(_arg(a, 0)) ? ',' : jsToString(a[0]);
    return _list(self)
        .map((v) => _nullish(v) ? '' : jsToString(v))
        .join(separator);
  }),
  'toString': _fn('toString', (_, self, _) => jsToString(self)),
  'reverse': _fn('reverse', (_, self, _) {
    final list = _list(self);
    final reversed = list.reversed.toList();
    list.setAll(0, reversed);
    return list;
  }),
  'indexOf': _fn('indexOf', (_, self, a) {
    final list = _list(self);
    final from = _relative(_arg(a, 1), list.length, 0);
    for (var i = from; i < list.length; i++) {
      if (jsStrictEquals(list[i], _arg(a, 0))) return i;
    }
    return -1;
  }),
  'lastIndexOf': _fn('lastIndexOf', (_, self, a) {
    final list = _list(self);
    for (var i = list.length - 1; i >= 0; i--) {
      if (jsStrictEquals(list[i], _arg(a, 0))) return i;
    }
    return -1;
  }),
  'includes': _fn('includes', (_, self, a) {
    final target = _arg(a, 0);
    return _list(self).any(
      (v) =>
          jsStrictEquals(v, target) ||
          (v is double && v.isNaN && target is double && target.isNaN),
    );
  }),
  'at': _fn('at', (_, self, a) {
    final list = _list(self);
    var i = _int(_arg(a, 0));
    if (i < 0) i += list.length;
    return i >= 0 && i < list.length ? list[i] : jsUndefined;
  }),
  'fill': _fn('fill', (_, self, a) {
    final list = _list(self);
    final start = _relative(_arg(a, 1), list.length, 0);
    final end = _relative(_arg(a, 2), list.length, list.length);
    for (var i = start; i < end; i++) {
      list[i] = _arg(a, 0);
    }
    return list;
  }),
  'flat': _fn('flat', (_, self, a) {
    final depth = _int(_arg(a, 0), 1);
    List<Object?> flatten(List<Object?> list, int level) => [
      for (final v in list)
        if (v is List<Object?> && level > 0) ...flatten(v, level - 1) else v,
    ];
    return flatten(_list(self), depth);
  }),
  'keys': _fn(
    'keys',
    (_, self, _) => <Object?>[for (var i = 0; i < _list(self).length; i++) i],
  ),
  'entries': _fn(
    'entries',
    (_, self, _) => <Object?>[
      for (final (i, v) in _list(self).indexed) <Object?>[i, v],
    ],
  ),
  'forEach': _fn('forEach', (js, self, a) async {
    final list = _list(self);
    for (var i = 0; i < list.length; i++) {
      await _callback(js, _arg(a, 0), [list[i], i, list], _arg(a, 1));
    }
    return jsUndefined;
  }),
  'map': _fn('map', (js, self, a) async {
    final list = _list(self);
    final out = <Object?>[];
    for (var i = 0; i < list.length; i++) {
      out.add(await _callback(js, _arg(a, 0), [list[i], i, list], _arg(a, 1)));
    }
    return out;
  }),
  'filter': _fn('filter', (js, self, a) async {
    final list = _list(self);
    final out = <Object?>[];
    for (var i = 0; i < list.length; i++) {
      final v = list[i];
      if (jsTruthy(await _callback(js, _arg(a, 0), [v, i, list], _arg(a, 1)))) {
        out.add(v);
      }
    }
    return out;
  }),
  'flatMap': _fn('flatMap', (js, self, a) async {
    final list = _list(self);
    final out = <Object?>[];
    for (var i = 0; i < list.length; i++) {
      final v = await _callback(js, _arg(a, 0), [list[i], i, list], _arg(a, 1));
      if (v is List) {
        out.addAll(v);
      } else {
        out.add(v);
      }
    }
    return out;
  }),
  'find': _fn('find', (js, self, a) async {
    final list = _list(self);
    for (var i = 0; i < list.length; i++) {
      if (jsTruthy(await _callback(js, _arg(a, 0), [list[i], i, list], null))) {
        return list[i];
      }
    }
    return jsUndefined;
  }),
  'findIndex': _fn('findIndex', (js, self, a) async {
    final list = _list(self);
    for (var i = 0; i < list.length; i++) {
      if (jsTruthy(await _callback(js, _arg(a, 0), [list[i], i, list], null))) {
        return i;
      }
    }
    return -1;
  }),
  'findLast': _fn('findLast', (js, self, a) async {
    final list = _list(self);
    for (var i = list.length - 1; i >= 0; i--) {
      if (jsTruthy(await _callback(js, _arg(a, 0), [list[i], i, list], null))) {
        return list[i];
      }
    }
    return jsUndefined;
  }),
  'some': _fn('some', (js, self, a) async {
    final list = _list(self);
    for (var i = 0; i < list.length; i++) {
      if (jsTruthy(await _callback(js, _arg(a, 0), [list[i], i, list], null))) {
        return true;
      }
    }
    return false;
  }),
  'every': _fn('every', (js, self, a) async {
    final list = _list(self);
    for (var i = 0; i < list.length; i++) {
      if (!jsTruthy(
        await _callback(js, _arg(a, 0), [list[i], i, list], null),
      )) {
        return false;
      }
    }
    return true;
  }),
  'reduce': _fn('reduce', (js, self, a) => _reduce(js, _list(self), a, false)),
  'reduceRight': _fn(
    'reduceRight',
    (js, self, a) => _reduce(js, _list(self), a, true),
  ),
  'sort': _fn('sort', (js, self, a) async {
    final list = _list(self);
    final compare = _arg(a, 0);
    final sorted = await _mergeSort(js, List<Object?>.of(list), compare);
    list.setAll(0, sorted);
    return list;
  }),
};

Future<Object?> _reduce(
  JsInterpreter js,
  List<Object?> list,
  List<Object?> a,
  bool right,
) async {
  final indexes = [for (var i = 0; i < list.length; i++) i];
  final order = right ? indexes.reversed.toList() : indexes;
  var position = 0;
  Object? accumulator;
  if (a.length > 1) {
    accumulator = a[1];
  } else {
    if (order.isEmpty) {
      throw jsTypeError('Reduce of empty array with no initial value');
    }
    accumulator = list[order.first];
    position = 1;
  }
  for (; position < order.length; position++) {
    final i = order[position];
    accumulator = await _callback(js, _arg(a, 0), [
      accumulator,
      list[i],
      i,
      list,
    ], null);
  }
  return accumulator;
}

/// A stable sort with a script comparator (which may be async).
Future<List<Object?>> _mergeSort(
  JsInterpreter js,
  List<Object?> items,
  Object? compare,
) async {
  Future<int> cmp(Object? x, Object? y) async {
    // undefined sorts last.
    if (_undefined(x)) return _undefined(y) ? 0 : 1;
    if (_undefined(y)) return -1;
    if (compare is JsCallable) {
      final r = jsToNumber(await js.call(compare, jsUndefined, [x, y]));
      return r.isNaN ? 0 : r.sign.toInt();
    }
    return jsToString(x).compareTo(jsToString(y));
  }

  Future<List<Object?>> sort(List<Object?> list) async {
    if (list.length < 2) return list;
    final middle = list.length ~/ 2;
    final left = await sort(list.sublist(0, middle));
    final right = await sort(list.sublist(middle));
    final out = <Object?>[];
    var i = 0;
    var j = 0;
    while (i < left.length && j < right.length) {
      if (await cmp(right[j], left[i]) < 0) {
        out.add(right[j++]);
      } else {
        out.add(left[i++]);
      }
    }
    out
      ..addAll(left.skip(i))
      ..addAll(right.skip(j));
    return out;
  }

  return sort(items);
}

/// Expands `$1`, `$&`, `$$` in a replacement string.
String _expand(String replacement, Match match) => replacement.replaceAllMapped(
  RegExp(r'\$(\$|&|\d{1,2}|<\w+>)'),
  (m) {
    final token = m.group(1)!;
    if (token == r'$') return r'$';
    if (token == '&') return match.group(0)!;
    if (token.startsWith('<')) {
      final name = token.substring(1, token.length - 1);
      return match is RegExpMatch && match.groupNames.contains(name)
          ? match.namedGroup(name) ?? ''
          : m.group(0)!;
    }
    final n = int.parse(token);
    return n >= 1 && n <= match.groupCount ? match.group(n) ?? '' : m.group(0)!;
  },
);

Future<String> _replace(
  JsInterpreter js,
  String text,
  Object? pattern,
  Object? replacement, {
  required bool all,
}) async {
  final Pattern search;
  var global = all;
  if (pattern is JsRegExp) {
    search = pattern.regExp;
    global = pattern.global;
    if (all && !global) {
      throw jsTypeError('replaceAll needs a regex with the g flag');
    }
  } else {
    search = RegExp(RegExp.escape(jsToString(pattern)));
  }
  final matches = global
      ? search.allMatches(text).toList()
      : [?search.allMatches(text).firstOrNull];
  final out = StringBuffer();
  var last = 0;
  for (final match in matches) {
    out.write(text.substring(last, match.start));
    if (replacement is JsCallable) {
      final result = await js.call(replacement, jsUndefined, [
        match.group(0),
        for (var g = 1; g <= match.groupCount; g++)
          match.group(g) ?? jsUndefined,
        match.start,
        text,
      ]);
      out.write(jsToString(result));
    } else {
      out.write(_expand(jsToString(replacement), match));
    }
    last = match.end;
  }
  out.write(text.substring(last));
  return out.toString();
}

List<Object?>? _matchArray(Match? match, String input) {
  if (match == null) return null;
  final out = <Object?>[
    for (var g = 0; g <= match.groupCount; g++) match.group(g) ?? jsUndefined,
  ];
  return out;
}

final _stringMethods = <String, JsNativeFunction>{
  'charAt': _fn('charAt', (_, self, a) {
    final s = _str(self);
    final i = _int(_arg(a, 0));
    return i >= 0 && i < s.length ? s[i] : '';
  }),
  'charCodeAt': _fn('charCodeAt', (_, self, a) {
    final s = _str(self);
    final i = _int(_arg(a, 0));
    return i >= 0 && i < s.length ? s.codeUnitAt(i) : double.nan;
  }),
  'codePointAt': _fn('codePointAt', (_, self, a) {
    final s = _str(self);
    final i = _int(_arg(a, 0));
    if (i < 0 || i >= s.length) return jsUndefined;
    return s.substring(i).runes.first;
  }),
  'at': _fn('at', (_, self, a) {
    final s = _str(self);
    var i = _int(_arg(a, 0));
    if (i < 0) i += s.length;
    return i >= 0 && i < s.length ? s[i] : jsUndefined;
  }),
  'indexOf': _fn(
    'indexOf',
    (_, self, a) => _str(self).indexOf(
      jsToString(_arg(a, 0)),
      _int(_arg(a, 1)).clamp(0, _str(self).length),
    ),
  ),
  'lastIndexOf': _fn(
    'lastIndexOf',
    (_, self, a) => _str(self).lastIndexOf(jsToString(_arg(a, 0))),
  ),
  'includes': _fn(
    'includes',
    (_, self, a) => _str(self).contains(jsToString(_arg(a, 0))),
  ),
  'startsWith': _fn(
    'startsWith',
    (_, self, a) => _str(self).startsWith(
      jsToString(_arg(a, 0)),
      _int(_arg(a, 1)).clamp(0, _str(self).length),
    ),
  ),
  'endsWith': _fn('endsWith', (_, self, a) {
    final s = _str(self);
    final end = _relative(_arg(a, 1), s.length, s.length);
    return s.substring(0, end).endsWith(jsToString(_arg(a, 0)));
  }),
  'slice': _fn('slice', (_, self, a) {
    final s = _str(self);
    final start = _relative(_arg(a, 0), s.length, 0);
    final end = _relative(_arg(a, 1), s.length, s.length);
    return start < end ? s.substring(start, end) : '';
  }),
  'substring': _fn('substring', (_, self, a) {
    final s = _str(self);
    var start = _int(_arg(a, 0)).clamp(0, s.length);
    var end = _undefined(_arg(a, 1)) ? s.length : _int(a[1]).clamp(0, s.length);
    if (start > end) (start, end) = (end, start);
    return s.substring(start, end);
  }),
  'substr': _fn('substr', (_, self, a) {
    final s = _str(self);
    final start = _relative(_arg(a, 0), s.length, 0);
    final length = _undefined(_arg(a, 1))
        ? s.length - start
        : _int(a[1]).clamp(0, s.length - start);
    return s.substring(start, start + length);
  }),
  'toUpperCase': _fn('toUpperCase', (_, self, _) => _str(self).toUpperCase()),
  'toLowerCase': _fn('toLowerCase', (_, self, _) => _str(self).toLowerCase()),
  'toLocaleUpperCase': _fn(
    'toLocaleUpperCase',
    (_, self, _) => _str(self).toUpperCase(),
  ),
  'toLocaleLowerCase': _fn(
    'toLocaleLowerCase',
    (_, self, _) => _str(self).toLowerCase(),
  ),
  'trim': _fn('trim', (_, self, _) => _str(self).trim()),
  'trimStart': _fn('trimStart', (_, self, _) => _str(self).trimLeft()),
  'trimEnd': _fn('trimEnd', (_, self, _) => _str(self).trimRight()),
  'padStart': _fn('padStart', (_, self, a) {
    final pad = _undefined(_arg(a, 1)) ? ' ' : jsToString(a[1]);
    return _pad(_str(self), _int(_arg(a, 0)), pad, start: true);
  }),
  'padEnd': _fn('padEnd', (_, self, a) {
    final pad = _undefined(_arg(a, 1)) ? ' ' : jsToString(a[1]);
    return _pad(_str(self), _int(_arg(a, 0)), pad, start: false);
  }),
  'repeat': _fn('repeat', (_, self, a) {
    final n = _int(_arg(a, 0));
    if (n < 0 || n > 1 << 20) throw jsRangeError('Invalid count value: $n');
    return _str(self) * n;
  }),
  'concat': _fn(
    'concat',
    (_, self, a) => _str(self) + a.map(jsToString).join(),
  ),
  'split': _fn('split', (_, self, a) {
    final s = _str(self);
    final separator = _arg(a, 0);
    final limit = _undefined(_arg(a, 1)) ? null : _int(a[1]);
    List<Object?> parts;
    if (_undefined(separator)) {
      parts = <Object?>[s];
    } else if (separator is JsRegExp) {
      parts = <Object?>[...s.split(separator.regExp)];
    } else {
      final sep = jsToString(separator);
      parts = <Object?>[...s.split(sep)];
      if (sep.isEmpty && s.isEmpty) parts = <Object?>[];
    }
    return limit == null ? parts : parts.take(limit).toList();
  }),
  'replace': _fn(
    'replace',
    (js, self, a) =>
        _replace(js, _str(self), _arg(a, 0), _arg(a, 1), all: false),
  ),
  'replaceAll': _fn(
    'replaceAll',
    (js, self, a) =>
        _replace(js, _str(self), _arg(a, 0), _arg(a, 1), all: true),
  ),
  'match': _fn('match', (_, self, a) {
    final s = _str(self);
    final pattern = _arg(a, 0);
    final regex = pattern is JsRegExp ? pattern : _makeRegExp([pattern]);
    if (regex.global) {
      final all = regex.regExp.allMatches(s).map((m) => m.group(0)).toList();
      return all.isEmpty ? null : <Object?>[...all];
    }
    return _matchArray(regex.regExp.firstMatch(s), s);
  }),
  'search': _fn('search', (_, self, a) {
    final pattern = _arg(a, 0);
    final regex = pattern is JsRegExp ? pattern : _makeRegExp([pattern]);
    return regex.regExp.firstMatch(_str(self))?.start ?? -1;
  }),
  'localeCompare': _fn(
    'localeCompare',
    (_, self, a) => _str(self).compareTo(jsToString(_arg(a, 0))).sign,
  ),
  'normalize': _fn('normalize', (_, self, _) => _str(self)),
  'toString': _fn('toString', (_, self, _) => _str(self)),
  'valueOf': _fn('valueOf', (_, self, _) => _str(self)),
};

String _pad(String s, int length, String pad, {required bool start}) {
  if (s.length >= length || pad.isEmpty) return s;
  final needed = length - s.length;
  final fill = (pad * (needed ~/ pad.length + 1)).substring(0, needed);
  return start ? '$fill$s' : '$s$fill';
}

final _numberMethods = <String, JsNativeFunction>{
  'toFixed': _fn('toFixed', (_, self, a) {
    final digits = _int(_arg(a, 0)).clamp(0, 100);
    final n = jsToNumber(self);
    if (!n.isFinite) return jsNumberToString(n);
    return n.toDouble().toStringAsFixed(digits);
  }),
  'toPrecision': _fn('toPrecision', (_, self, a) {
    final n = jsToNumber(self);
    if (_undefined(_arg(a, 0)) || !n.isFinite) return jsNumberToString(n);
    return n.toDouble().toStringAsPrecision(_int(a[0]).clamp(1, 100));
  }),
  'toString': _fn('toString', (_, self, a) {
    final radix = _undefined(_arg(a, 0)) ? 10 : _int(a[0]);
    if (self is int && radix != 10) return self.toRadixString(radix);
    return jsToString(self);
  }),
  'toLocaleString': _fn('toLocaleString', (_, self, _) => jsToString(self)),
  'valueOf': _fn('valueOf', (_, self, _) => self),
};

DateTime _local(Object? self) {
  if (self is! JsDate) throw jsTypeError('this is not a Date object.');
  if (!self.valid) return DateTime.fromMillisecondsSinceEpoch(0);
  return DateTime.fromMillisecondsSinceEpoch(self.time.toInt());
}

DateTime _utc(Object? self) {
  if (self is! JsDate) throw jsTypeError('this is not a Date object.');
  return self.valid ? self.utc : DateTime.fromMillisecondsSinceEpoch(0);
}

Object? _datePart(
  Object? self,
  int Function(DateTime) part, {
  bool utc = false,
}) {
  if (self is JsDate && !self.valid) return double.nan;
  return part(utc ? _utc(self) : _local(self));
}

/// Sets parts of a date, as `setHours(h, m)` does. [first] is the index of
/// the first part set, in year, month, day, hours, minutes, seconds, ms.
Object? _setDate(
  Object? self,
  List<Object?> a,
  int first, {
  required bool utc,
}) {
  if (self is! JsDate) throw jsTypeError('this is not a Date object.');
  final d = utc ? _utc(self) : _local(self);
  final parts = [
    d.year,
    d.month - 1,
    d.day,
    d.hour,
    d.minute,
    d.second,
    d.millisecond,
  ];
  for (final (i, v) in a.indexed) {
    if (first + i >= parts.length) break;
    final n = jsToNumber(v);
    if (!n.isFinite) {
      self.time = double.nan;
      return self.time;
    }
    parts[first + i] = n.toInt();
  }
  self.time = _dateFromParts(parts, utc: utc);
  return self.time;
}

String _two(int n) => n.toString().padLeft(2, '0');

final _dateMethods = <String, JsNativeFunction>{
  'getTime': _fn('getTime', (_, self, _) => (self as JsDate).time),
  'valueOf': _fn('valueOf', (_, self, _) => (self as JsDate).time),
  'toISOString': _fn('toISOString', (_, self, _) {
    final date = self as JsDate;
    if (!date.valid) throw jsRangeError('Invalid time value');
    return '$date';
  }),
  'toJSON': _fn(
    'toJSON',
    (_, self, _) => (self as JsDate).valid ? '$self' : null,
  ),
  'toString': _fn('toString', (_, self, _) => jsToString(self)),
  'toUTCString': _fn('toUTCString', (_, self, _) => jsToString(self)),
  'toDateString': _fn('toDateString', (_, self, _) {
    final d = _local(self);
    return '${d.year}-${_two(d.month)}-${_two(d.day)}';
  }),
  'toLocaleDateString': _fn('toLocaleDateString', (_, self, _) {
    final d = _local(self);
    return '${d.year}-${_two(d.month)}-${_two(d.day)}';
  }),
  'toLocaleTimeString': _fn('toLocaleTimeString', (_, self, _) {
    final d = _local(self);
    return '${_two(d.hour)}:${_two(d.minute)}:${_two(d.second)}';
  }),
  'toLocaleString': _fn('toLocaleString', (_, self, _) {
    final d = _local(self);
    return '${d.year}-${_two(d.month)}-${_two(d.day)} '
        '${_two(d.hour)}:${_two(d.minute)}:${_two(d.second)}';
  }),
  'getTimezoneOffset': _fn(
    'getTimezoneOffset',
    (_, self, _) => -_local(self).timeZoneOffset.inMinutes,
  ),
  'getFullYear': _fn('getFullYear', (_, s, _) => _datePart(s, (d) => d.year)),
  'getMonth': _fn('getMonth', (_, s, _) => _datePart(s, (d) => d.month - 1)),
  'getDate': _fn('getDate', (_, s, _) => _datePart(s, (d) => d.day)),
  'getDay': _fn('getDay', (_, s, _) => _datePart(s, (d) => d.weekday % 7)),
  'getHours': _fn('getHours', (_, s, _) => _datePart(s, (d) => d.hour)),
  'getMinutes': _fn('getMinutes', (_, s, _) => _datePart(s, (d) => d.minute)),
  'getSeconds': _fn('getSeconds', (_, s, _) => _datePart(s, (d) => d.second)),
  'getMilliseconds': _fn(
    'getMilliseconds',
    (_, s, _) => _datePart(s, (d) => d.millisecond),
  ),
  'getUTCFullYear': _fn(
    'getUTCFullYear',
    (_, s, _) => _datePart(s, (d) => d.year, utc: true),
  ),
  'getUTCMonth': _fn(
    'getUTCMonth',
    (_, s, _) => _datePart(s, (d) => d.month - 1, utc: true),
  ),
  'getUTCDate': _fn(
    'getUTCDate',
    (_, s, _) => _datePart(s, (d) => d.day, utc: true),
  ),
  'getUTCDay': _fn(
    'getUTCDay',
    (_, s, _) => _datePart(s, (d) => d.weekday % 7, utc: true),
  ),
  'getUTCHours': _fn(
    'getUTCHours',
    (_, s, _) => _datePart(s, (d) => d.hour, utc: true),
  ),
  'getUTCMinutes': _fn(
    'getUTCMinutes',
    (_, s, _) => _datePart(s, (d) => d.minute, utc: true),
  ),
  'getUTCSeconds': _fn(
    'getUTCSeconds',
    (_, s, _) => _datePart(s, (d) => d.second, utc: true),
  ),
  'getUTCMilliseconds': _fn(
    'getUTCMilliseconds',
    (_, s, _) => _datePart(s, (d) => d.millisecond, utc: true),
  ),
  'setTime': _fn('setTime', (_, self, a) {
    final date = self as JsDate;
    date.time = _timeClip(jsToNumber(_arg(a, 0)));
    return date.time;
  }),
  'setFullYear': _fn('setFullYear', (_, s, a) => _setDate(s, a, 0, utc: false)),
  'setMonth': _fn('setMonth', (_, s, a) => _setDate(s, a, 1, utc: false)),
  'setDate': _fn('setDate', (_, s, a) => _setDate(s, a, 2, utc: false)),
  'setHours': _fn('setHours', (_, s, a) => _setDate(s, a, 3, utc: false)),
  'setMinutes': _fn('setMinutes', (_, s, a) => _setDate(s, a, 4, utc: false)),
  'setSeconds': _fn('setSeconds', (_, s, a) => _setDate(s, a, 5, utc: false)),
  'setMilliseconds': _fn(
    'setMilliseconds',
    (_, s, a) => _setDate(s, a, 6, utc: false),
  ),
  'setUTCFullYear': _fn(
    'setUTCFullYear',
    (_, s, a) => _setDate(s, a, 0, utc: true),
  ),
  'setUTCMonth': _fn('setUTCMonth', (_, s, a) => _setDate(s, a, 1, utc: true)),
  'setUTCDate': _fn('setUTCDate', (_, s, a) => _setDate(s, a, 2, utc: true)),
  'setUTCHours': _fn('setUTCHours', (_, s, a) => _setDate(s, a, 3, utc: true)),
  'setUTCMinutes': _fn(
    'setUTCMinutes',
    (_, s, a) => _setDate(s, a, 4, utc: true),
  ),
  'setUTCSeconds': _fn(
    'setUTCSeconds',
    (_, s, a) => _setDate(s, a, 5, utc: true),
  ),
  'setUTCMilliseconds': _fn(
    'setUTCMilliseconds',
    (_, s, a) => _setDate(s, a, 6, utc: true),
  ),
};

final _regExpMethods = <String, JsNativeFunction>{
  'test': _fn('test', (_, self, a) => _exec(self as JsRegExp, a) != null),
  'exec': _fn('exec', (_, self, a) => _exec(self as JsRegExp, a)),
  'toString': _fn('toString', (_, self, _) => '$self'),
};

List<Object?>? _exec(JsRegExp regex, List<Object?> a) {
  final input = jsToString(_arg(a, 0));
  final sticky = regex.global || regex.flags.contains('y');
  final from = sticky ? regex.lastIndex : 0;
  if (from > input.length) {
    regex.lastIndex = 0;
    return null;
  }
  final match = regex.regExp.allMatches(input, from).firstOrNull;
  if (sticky) regex.lastIndex = match?.end ?? 0;
  return _matchArray(match, input);
}

final _functionMethods = <String, JsNativeFunction>{
  'call': _fn(
    'call',
    (js, self, a) =>
        js.call(self, _arg(a, 0), a.length > 1 ? a.sublist(1) : []),
  ),
  'apply': _fn('apply', (js, self, a) async {
    final args = _nullish(_arg(a, 1)) ? <Object?>[] : await js.iterate(a[1]);
    return js.call(self, _arg(a, 0), args);
  }),
  'bind': _fn(
    'bind',
    (_, self, a) => JsBoundFunction(
      self!,
      _arg(a, 0),
      a.length > 1 ? a.sublist(1) : const [],
    ),
  ),
  'toString': _fn('toString', (_, self, _) => jsToString(self)),
};

final _objectIdMethods = <String, JsNativeFunction>{
  'toString': _fn('toString', (_, self, _) => (self as ObjectId).oid),
  'toHexString': _fn('toHexString', (_, self, _) => (self as ObjectId).oid),
  'toJSON': _fn('toJSON', (_, self, _) => (self as ObjectId).oid),
  'valueOf': _fn('valueOf', (_, self, _) => (self as ObjectId).oid),
  'getTimestamp': _fn(
    'getTimestamp',
    (_, self, _) => JsDate.fromDateTime((self as ObjectId).dateTime),
  ),
  'equals': _fn('equals', (_, self, a) {
    final other = _arg(a, 0);
    final oid = (self as ObjectId).oid;
    return other is ObjectId ? other.oid == oid : jsToString(other) == oid;
  }),
};

final _bsonMethods = <String, JsNativeFunction>{
  'toString': _fn('toString', (_, self, _) => '$self'),
  'toJSON': _fn('toJSON', (_, self, _) => '$self'),
  'valueOf': _fn('valueOf', (_, self, _) => jsToPrimitive(self, number: true)),
  'toNumber': _fn('toNumber', (_, self, _) => jsToNumber(self)),
  'toInt': _fn('toInt', (_, self, _) => jsToNumber(self).truncate()),
  'equals': _fn('equals', (_, self, a) => '$self' == jsToString(_arg(a, 0))),
};
