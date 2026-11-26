import 'package:db_client/drivers/sql_formatter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('puts clauses on their own lines with items indented', () {
    expect(
      formatSql(
        'select a, count(*) from users u left join orders o on o.uid = u.id '
        "where u.age between 1 and 5 and u.name like 'a%' "
        'group by a order by a desc limit 10',
      ),
      'SELECT\n'
      '  a,\n'
      '  count(*)\n'
      'FROM\n'
      '  users u\n'
      '  LEFT JOIN orders o ON o.uid = u.id\n'
      'WHERE\n'
      '  u.age BETWEEN 1 AND 5\n'
      "  AND u.name LIKE 'a%'\n"
      'GROUP BY\n'
      '  a\n'
      'ORDER BY\n'
      '  a DESC\n'
      'LIMIT 10\n',
    );
  });

  test('indents subqueries and separates statements', () {
    expect(
      formatSql('select * from t where id in (select id from s);select 1'),
      'SELECT\n'
      '  *\n'
      'FROM\n'
      '  t\n'
      'WHERE\n'
      '  id IN (\n'
      '    SELECT\n'
      '      id\n'
      '    FROM\n'
      '      s\n'
      '  );\n'
      '\n'
      'SELECT\n'
      '  1\n',
    );
  });

  test('keeps strings, quoted names and comments verbatim', () {
    expect(
      formatSql(
        "select 'a,  from' as \"Select\", \$\$ where \$\$ -- note\nfrom t",
      ),
      'SELECT\n'
      "  'a,  from' AS \"Select\",\n"
      '  \$\$ where \$\$ -- note\n'
      'FROM\n'
      '  t\n',
    );
  });

  test('backslash escapes only where the engine uses them', () {
    const sql = r"select 'it\'s, from' from t";
    expect(
      formatSql(sql, backslashEscapes: true),
      'SELECT\n'
      r"  'it\'s, from'"
      '\nFROM\n  t\n',
    );
    expect(
      formatSql(r"select E'a\'b', 'c\'"),
      'SELECT\n'
      r"  E'a\'b',"
      '\n'
      r"  'c\'"
      '\n',
    );
  });

  test('formats UPDATE, INSERT and CREATE TABLE', () {
    expect(
      formatSql("update users set name = 'x', age = age + 1 where id = \$1"),
      'UPDATE users\n'
      'SET\n'
      "  name = 'x',\n"
      '  age = age + 1\n'
      'WHERE\n'
      '  id = \$1\n',
    );
    expect(
      formatSql('insert into t (a, b) values (1, 2), (3, now()::date)'),
      'INSERT INTO t (a, b)\n'
      'VALUES\n'
      '  (1, 2),\n'
      '  (3, now()::date)\n',
    );
    expect(
      formatSql('create table t (id int primary key, name text not null)'),
      'CREATE TABLE t (\n'
      '  id int PRIMARY KEY,\n'
      '  name text NOT NULL\n'
      ')\n',
    );
  });

  test('keeps window clauses and function names inline', () {
    expect(
      formatSql(
        'select left(name, 2), row_number() over (partition by a '
        'order by b) from t',
      ),
      'SELECT\n'
      '  left(name, 2),\n'
      '  row_number() OVER (PARTITION BY a ORDER BY b)\n'
      'FROM\n'
      '  t\n',
    );
  });

  test('keeps a trailing comment on the line it ends', () {
    expect(
      formatSql('select a, -- first\n  b\n-- own line\nfrom t'),
      'SELECT\n'
      '  a, -- first\n'
      '  b\n'
      '  -- own line\n'
      'FROM\n'
      '  t\n',
    );
  });

  test('MySQL # comments end their line', () {
    expect(
      formatSql('select a, # note\n b from t', hashComments: true),
      'SELECT\n'
      '  a, # note\n'
      '  b\n'
      'FROM\n'
      '  t\n',
    );
  });

  test('CREATE TABLE AS SELECT keeps calls inline', () {
    expect(
      formatSql('create table t as select count(*), max(x) from y'),
      'CREATE TABLE t AS\n'
      'SELECT\n'
      '  count(*),\n'
      '  max(x)\n'
      'FROM\n'
      '  y\n',
    );
  });

  test('a BETWEEN in parentheses does not swallow later conditions', () {
    expect(
      formatSql('select 1 where (a between 1 and 2) and b = 1 and c = 2'),
      'SELECT\n'
      '  1\n'
      'WHERE\n'
      '  (a BETWEEN 1 AND 2)\n'
      '  AND b = 1\n'
      '  AND c = 2\n',
    );
  });
}
