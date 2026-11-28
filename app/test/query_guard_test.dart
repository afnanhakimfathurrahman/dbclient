import 'package:db_client/drivers/query_guard.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('classifySql', () {
    const read = StatementKind.read;
    const write = StatementKind.write;
    const destructive = StatementKind.destructive;

    final cases = {
      'SELECT * FROM users': read,
      '  -- note\n select 1': read,
      'WITH t AS (SELECT 1) SELECT * FROM t': read,
      'EXPLAIN SELECT 1': read,
      'SHOW TABLES': read,
      'BEGIN': read,
      "SELECT 'DELETE FROM x' AS text": read,
      'SELECT data #>> \'{a}\' FROM t': read,
      'INSERT INTO t VALUES (1)': write,
      'UPDATE t SET a = 1 WHERE id = 2': write,
      'DELETE FROM t WHERE id = 2': write,
      'CREATE TABLE t (id int)': write,
      'ALTER TABLE t ADD COLUMN b int': write,
      'SET search_path = x': write,
      'WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d': write,
      'EXPLAIN ANALYZE UPDATE t SET a = 1 WHERE id = 1': write,
      'SELECT * INTO copy FROM t': write,
      'DO \$\$ BEGIN END \$\$': write,
      'DROP TABLE t': destructive,
      'truncate t': destructive,
      'DELETE FROM t': destructive,
      'UPDATE t SET a = 1': destructive,
      "UPDATE t SET note = 'where'": destructive,
      'ALTER TABLE t DROP COLUMN b': destructive,
      '/* x */ DROP DATABASE prod': destructive,
    };
    for (final MapEntry(key: sql, value: kind) in cases.entries) {
      test(sql, () => expect(classifySql(sql), kind));
    }
  });

  test('MongoDB writes', () {
    expect(isMongoWriteCommand({'find': 'users'}), isFalse);
    expect(isMongoWriteCommand({'delete': 'users', 'deletes': []}), isTrue);
    expect(isMongoWriteCommand({'dropDatabase': 1}), isTrue);
    expect(
      isMongoWritePipeline([
        {r'$match': {}},
        {r'$out': 'copy'},
      ]),
      isTrue,
    );
    expect(isMongoScriptDestructive('db.users.deleteMany({})'), isTrue);
    expect(isMongoScriptDestructive('db.users.find({})'), isFalse);
    expect(
      isMongoScriptDestructive('// db.users.drop()\ndb.x.find()'),
      isFalse,
    );
  });

  test('Redis writes', () {
    expect(isRedisWrite(['get', 'k']), isFalse);
    expect(isRedisWrite(['SCAN', '0']), isFalse);
    expect(isRedisWrite(['CONFIG', 'GET', 'databases']), isFalse);
    expect(isRedisWrite(['CONFIG', 'SET', 'x', 'y']), isTrue);
    expect(isRedisWrite(['SET', 'k', 'v']), isTrue);
    expect(isRedisWrite(['FLUSHALL']), isTrue);
    expect(isRedisWrite(['EVAL', 'return 1', '0']), isTrue);
  });
}
