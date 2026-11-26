import 'dart:async';

/// Runs tasks one after another, for drivers whose connections take one
/// operation at a time (SQL Server, Oracle) while the navigator and
/// inspector load metadata concurrently.
class SerialQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() task) {
    final result = _tail.then((_) => task());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }
}

/// Whether [sql] is a query whose rows can be streamed: a SELECT (not
/// SELECT … INTO), VALUES or a WITH that ends in a SELECT. Leading
/// comments and parentheses are skipped.
bool isRowQuery(String sql) {
  final text = sql
      .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), ' ')
      .replaceAll(RegExp(r'--[^\n]*'), ' ')
      .replaceFirst(RegExp(r'^[\s(]+'), '')
      .toUpperCase();
  // Literals can't contain the keywords checked below.
  final code = text.replaceAll(RegExp(r"'(?:[^']|'')*'"), "''");
  if (code.startsWith('SELECT')) {
    return !RegExp(r'\bINTO\b').hasMatch(code);
  }
  if (code.startsWith('WITH')) {
    return !RegExp(r'\b(INSERT|UPDATE|DELETE|MERGE)\b').hasMatch(code) &&
        !RegExp(r'\bINTO\b').hasMatch(code);
  }
  return code.startsWith('VALUES');
}
