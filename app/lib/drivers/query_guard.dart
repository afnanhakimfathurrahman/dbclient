/// Classifies statements for read-only connections and the production
/// guard. A best-effort text check: read-only PostgreSQL and MySQL
/// connections are also read-only on the server.
library;

import 'driver.dart';

enum StatementKind {
  /// Reads, or only changes session state (transactions, USE).
  read,
  write,

  /// Drops or empties data: DROP, TRUNCATE, ALTER ... DROP, or DELETE /
  /// UPDATE without WHERE.
  destructive,
}

extension ReadOnlyConfig on ConnectionConfig {
  /// Set in the connection dialog; only reads are allowed.
  bool get readOnly => options['readOnly'] == 'true';
}

/// Thrown when a read-only connection is asked to write.
DriverException readOnlyError(String what) =>
    DriverException('Read-only connection: $what is not allowed');

const _readKeywords = {
  'SELECT', 'WITH', 'SHOW', 'EXPLAIN', 'DESCRIBE', 'DESC', 'VALUES', //
  'TABLE', 'USE', 'BEGIN', 'START', 'COMMIT', 'ROLLBACK', 'END', //
  'SAVEPOINT', 'RELEASE', 'FETCH', 'CLOSE',
};

// `#` starts a MySQL comment, but not PostgreSQL's `#>`, `#>>` or `#-`.
final _comment = RegExp(r'--[^\n]*|#(?![>\-])[^\n]*|/\*[\s\S]*?\*/');
final _quoted = RegExp(
  r"'(?:[^']|'')*'|"
  r'"(?:[^"]|"")*"|`[^`]*`',
);
final _word = RegExp(r'[A-Za-z_]+');
final _writeWord = RegExp(
  r'\b(INSERT|UPDATE|DELETE|MERGE|UPSERT|REPLACE)\b',
  caseSensitive: false,
);
final _into = RegExp(r'\bINTO\b', caseSensitive: false);
final _where = RegExp(r'\bWHERE\b', caseSensitive: false);
final _alterDrop = RegExp(r'\bDROP\b', caseSensitive: false);

/// [sql] without comments and string or quoted-name contents.
String _code(String sql) =>
    sql.replaceAll(_comment, ' ').replaceAll(_quoted, "''");

StatementKind classifySql(String sql) {
  final code = _code(sql);
  final words = _word.allMatches(code).map((m) => m[0]!.toUpperCase());
  final first = words.firstOrNull;
  if (first == null) return StatementKind.read;
  switch (first) {
    case 'DROP' || 'TRUNCATE':
      return StatementKind.destructive;
    case 'DELETE' || 'UPDATE':
      return _where.hasMatch(code)
          ? StatementKind.write
          : StatementKind.destructive;
    case 'ALTER':
      return _alterDrop.hasMatch(code)
          ? StatementKind.destructive
          : StatementKind.write;
  }
  if (!_readKeywords.contains(first)) return StatementKind.write;
  // A CTE or EXPLAIN ANALYZE can wrap a write; SELECT ... INTO creates a
  // table.
  if (_writeWord.hasMatch(code)) return StatementKind.write;
  if (first == 'SELECT' && _into.hasMatch(code)) return StatementKind.write;
  return StatementKind.read;
}

/// MongoDB commands that change data or schema.
const _mongoWriteCommands = {
  'insert', 'update', 'delete', 'findandmodify', 'create', 'drop', //
  'dropdatabase', 'createindexes', 'dropindexes', 'renamecollection', //
  'collmod', 'bulkwrite', 'createuser', 'dropuser', 'updateuser', //
  'converttocapped', 'compact', 'clonecollectionascapped',
};

/// True if [command] (a MongoDB command document) writes.
bool isMongoWriteCommand(Map<String, dynamic> command) {
  final name = command.keys.firstOrNull?.toLowerCase();
  return name != null && _mongoWriteCommands.contains(name);
}

/// True if an aggregation pipeline writes its output.
bool isMongoWritePipeline(List<Map<String, dynamic>> pipeline) =>
    pipeline.any((s) => s.containsKey(r'$out') || s.containsKey(r'$merge'));

final _mongoDestructive = RegExp(
  r'\.(drop|dropDatabase|deleteMany|remove)\s*\(',
);

/// True if a MongoDB shell script drops or bulk-deletes.
bool isMongoScriptDestructive(String script) => _mongoDestructive.hasMatch(
  // Strings first, so "http://…" isn't taken for a comment.
  script.replaceAll(_quoted, "''").replaceAll(_jsComment, ' '),
);

final _jsComment = RegExp(r'//[^\n]*|/\*[\s\S]*?\*/');

/// Redis commands allowed on a read-only connection.
const _redisReadCommands = {
  'GET', 'MGET', 'GETRANGE', 'STRLEN', 'EXISTS', 'TYPE', 'TTL', 'PTTL', //
  'EXPIRETIME', 'PEXPIRETIME', 'KEYS', 'SCAN', 'RANDOMKEY', 'DBSIZE', //
  'HGET', 'HMGET', 'HGETALL', 'HKEYS', 'HVALS', 'HLEN', 'HEXISTS', //
  'HSTRLEN', 'HSCAN', 'HRANDFIELD', 'LRANGE', 'LLEN', 'LINDEX', 'LPOS', //
  'SMEMBERS', 'SCARD', 'SISMEMBER', 'SMISMEMBER', 'SSCAN', 'SRANDMEMBER', //
  'SINTER', 'SUNION', 'SDIFF', 'ZRANGE', 'ZRANGEBYSCORE', 'ZRANGEBYLEX', //
  'ZREVRANGE', 'ZREVRANGEBYSCORE', 'ZREVRANGEBYLEX', 'ZCARD', 'ZSCORE', //
  'ZMSCORE', 'ZRANK', 'ZREVRANK', 'ZCOUNT', 'ZLEXCOUNT', 'ZSCAN', //
  'XRANGE', 'XREVRANGE', 'XLEN', 'XINFO', 'XREAD', 'PFCOUNT', 'GETBIT', //
  'BITCOUNT', 'BITPOS', 'GEOPOS', 'GEODIST', 'GEOHASH', 'GEOSEARCH', //
  'MEMORY', 'OBJECT', 'DUMP', 'INFO', 'PING', 'ECHO', 'TIME', 'SELECT', //
  'TOUCH', 'LASTSAVE', 'ROLE', 'COMMAND', 'JSON.GET', 'JSON.TYPE', //
  'JSON.STRLEN', 'JSON.OBJKEYS', 'JSON.OBJLEN', 'JSON.ARRLEN',
};

/// Commands whose read-only forms depend on the subcommand.
const _redisReadSubcommands = {
  'CONFIG': {'GET'},
  'CLIENT': {'LIST', 'INFO', 'GETNAME', 'ID'},
  'JSON.DEBUG': {'MEMORY'},
  'SLOWLOG': {'GET', 'LEN'},
  'LATENCY': {'LATEST', 'HISTORY'},
};

/// True if a Redis command may change data or server state.
bool isRedisWrite(List<String> args) {
  if (args.isEmpty) return false;
  final name = args.first.toUpperCase();
  if (_redisReadSubcommands[name] case final subs?) {
    return args.length < 2 || !subs.contains(args[1].toUpperCase());
  }
  return !_redisReadCommands.contains(name);
}
