import 'package:db_client/drivers/serial_queue.dart';
import 'package:db_client/drivers/sql_splitter.dart';
import 'package:flutter_test/flutter_test.dart';

List<String> _split(String sql, SqlBlocks blocks) => [
  for (final s in splitSql(sql, blocks: blocks)) s.text,
];

void main() {
  group('PL/SQL', () {
    test('a block keeps its semicolons and ends at a slash line', () {
      expect(
        _split(
          'select 1 from dual;\n'
          'begin\n  insert into t values (1);\n  commit;\nend;\n/\n'
          'select 2 from dual',
          SqlBlocks.plsql,
        ),
        [
          'select 1 from dual',
          'begin\n  insert into t values (1);\n  commit;\nend;',
          'select 2 from dual',
        ],
      );
    });

    test('CREATE OR REPLACE PROCEDURE is a block', () {
      expect(
        _split(
          'create or replace procedure p as\nbegin\n  null;\nend;\n/\n',
          SqlBlocks.plsql,
        ),
        ['create or replace procedure p as\nbegin\n  null;\nend;'],
      );
    });

    test('a slash inside a string does not end the block', () {
      expect(_split("begin\n  x := '\n/\n';\nend;\n/", SqlBlocks.plsql), [
        "begin\n  x := '\n/\n';\nend;",
      ]);
    });
  });

  group('T-SQL', () {
    test('GO lines end batches; procedure bodies keep semicolons', () {
      expect(
        _split(
          'create procedure p as\nbegin\n  select 1;\n  select 2;\nend\ngo\n'
          'select 3;\nselect 4\nGO',
          SqlBlocks.tsql,
        ),
        [
          'create procedure p as\nbegin\n  select 1;\n  select 2;\nend',
          'select 3',
          'select 4',
        ],
      );
    });

    test('DECLARE scripts run as one batch', () {
      expect(_split('declare @x int = 1;\nselect @x;', SqlBlocks.tsql), [
        'declare @x int = 1;\nselect @x;',
      ]);
    });

    test('BEGIN TRANSACTION is a plain statement', () {
      expect(
        _split('begin transaction;\nupdate t set a = 1;', SqlBlocks.tsql),
        ['begin transaction', 'update t set a = 1'],
      );
    });
  });

  test('other engines split on every semicolon as before', () {
    expect(_split('begin;\nselect 1;\n/\n', SqlBlocks.none), [
      'begin',
      'select 1',
      '/',
    ]);
  });

  test('isRowQuery', () {
    expect(isRowQuery('-- hi\n(select 1)'), isTrue);
    expect(isRowQuery('with a as (select 1) select * from a'), isTrue);
    expect(isRowQuery('with a as (select 1) delete from t'), isFalse);
    expect(isRowQuery('select * into t2 from t'), isFalse);
    expect(isRowQuery("select 'insert into' from t"), isTrue);
    expect(isRowQuery('update t set a = 1'), isFalse);
    expect(isRowQuery('exec dbo.p'), isFalse);
  });
}
