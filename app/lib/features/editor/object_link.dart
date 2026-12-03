/// Finding the table or view named under the pointer in the SQL editor,
/// for Ctrl/Cmd+click and the context menu's Open action.
library;

import '../../drivers/driver.dart';
import 'sql_completion.dart';

/// A name segment: its text without quotes, and whether it was quoted.
typedef NamePart = ({String name, bool quoted});

typedef _Token = (int start, int end, NamePart? part);

/// The dotted name in [line] at [offset], up to and including the segment
/// at [offset] (`public` for a click on `public` in `public.users`); null
/// when [offset] is not on a name, or is in a string or comment.
List<NamePart>? namePartsAt(String line, int offset) {
  final tokens = _tokens(line);
  final at = _tokenAt(tokens, offset);
  if (at == null) return null;

  final parts = <NamePart>[tokens[at].$3!];
  var k = at;
  while (k >= 2 &&
      line[tokens[k - 1].$1] == '.' &&
      tokens[k - 1].$3 == null &&
      tokens[k - 2].$3 != null &&
      tokens[k - 2].$2 == tokens[k - 1].$1 &&
      tokens[k - 1].$2 == tokens[k].$1) {
    parts.insert(0, tokens[k - 2].$3!);
    k -= 2;
  }
  return parts;
}

/// Where the name segment at [offset] in [line] starts and ends, quotes
/// included: what Ctrl/Cmd+hover underlines. Null like [namePartsAt].
(int start, int end)? nameRangeAt(String line, int offset) {
  final tokens = _tokens(line);
  final at = _tokenAt(tokens, offset);
  return at == null ? null : (tokens[at].$1, tokens[at].$2);
}

/// The name token under [offset]; one ending at it counts, so a click just
/// after the last letter still finds the name.
int? _tokenAt(List<_Token> tokens, int offset) {
  int? at;
  for (var k = 0; k < tokens.length; k++) {
    final (start, end, part) = tokens[k];
    if (part != null && start <= offset && offset <= end) {
      at = k;
      if (offset < end) break;
    }
  }
  return at;
}

/// [line] cut into names (with their text), strings, dots and other
/// characters (without); a line comment ends it.
List<_Token> _tokens(String line) {
  final tokens = <_Token>[];
  final ident = RegExp(r'[\p{L}_][\p{L}\p{N}_$]*', unicode: true);
  var i = 0;
  while (i < line.length) {
    final ch = line[i];
    if (line.startsWith('--', i)) break;
    if (ch == "'") {
      var j = i + 1;
      while (j < line.length) {
        if (line[j] == "'") {
          if (j + 1 < line.length && line[j + 1] == "'") {
            j += 2;
            continue;
          }
          break;
        }
        j++;
      }
      tokens.add((i, j + 1, null));
      i = j + 1;
    } else if (ch == '"' || ch == '`') {
      final buf = StringBuffer();
      var j = i + 1;
      while (j < line.length) {
        if (line[j] == ch) {
          if (j + 1 < line.length && line[j + 1] == ch) {
            buf.write(ch);
            j += 2;
            continue;
          }
          break;
        }
        buf.write(line[j]);
        j++;
      }
      tokens.add((i, j + 1, (name: buf.toString(), quoted: true)));
      i = j + 1;
    } else if (ident.matchAsPrefix(line, i) case final m?) {
      tokens.add((i, m.end, (name: m[0]!, quoted: false)));
      i = m.end;
    } else {
      // Dots are kept as their own token; anything else separates names.
      tokens.add((i, i + 1, null));
      i++;
    }
  }
  return tokens;
}

/// The table, view or other object [parts] names in [catalog], from
/// metadata that's already loaded. Unqualified names are looked up in the
/// default schema, then in any loaded schema that has a single match.
DbObject? resolveObject(SqlCatalog catalog, List<NamePart> parts) {
  final name = parts.last;
  if (parts.length >= 2) {
    final schema = parts[parts.length - 2];
    final schemaName = _matchItem(
      catalog.schemas() ?? const <String>[],
      schema,
      (s) => s,
    );
    return _find(catalog.objects(schemaName ?? schema.name), name);
  }
  if (catalog.defaultSchema case final schema?) {
    if (_find(catalog.objects(schema), name) case final object?) {
      return object;
    }
  }
  final found = [
    for (final schema in catalog.schemas() ?? const <String>[])
      if (schema != catalog.defaultSchema)
        ?_find(catalog.objects(schema), name),
  ];
  return found.length == 1 ? found.single : null;
}

DbObject? _find(List<DbObject>? objects, NamePart name) =>
    objects == null ? null : _matchItem(objects, name, (o) => o.name);

/// Quoted names match exactly; unquoted ones ignore case, preferring an
/// exact match.
T? _matchItem<T>(List<T> items, NamePart part, String Function(T) key) {
  for (final item in items) {
    if (key(item) == part.name) return item;
  }
  if (part.quoted) return null;
  final lower = part.name.toLowerCase();
  for (final item in items) {
    if (key(item).toLowerCase() == lower) return item;
  }
  return null;
}
