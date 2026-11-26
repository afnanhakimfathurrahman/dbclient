import 'dart:typed_data';

import 'package:db_client/drivers/connection_uri.dart';
import 'package:db_client/drivers/driver.dart';
import 'package:db_client/drivers/sql_dialect.dart';
import 'package:db_client/state/data_filter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SQL Server', () {
    const d = SqlServerDialect();

    test('quotes names with brackets and strings as N literals', () {
      expect(d.qualifiedName('dbo', 'a]b'), '[dbo].[a]]b]');
      expect(d.quoteLiteral("it's"), "N'it''s'");
    });

    test('limits the Data tab query with TOP', () {
      expect(
        buildSelectSql(d, 'dbo', 'users', filter: 'id > 1', limit: 50),
        'SELECT TOP (50) * FROM [dbo].[users] WHERE id > 1',
      );
      expect(
        buildSelectSql(d, 'dbo', 'users', limit: null),
        'SELECT * FROM [dbo].[users]',
      );
    });

    test('edits binary as 0x hex and keeps it unquoted', () {
      final text = d.editText(Uint8List.fromList([1, 171]), 'varbinary(16)');
      expect(text, '0x01AB');
      expect(d.typedLiteral(text, 'varbinary(16)'), '0x01AB');
      expect(d.typedLiteral('0x01', 'nvarchar(10)'), "N'0x01'");
      expect(d.editText(true, 'bit'), '1');
    });
  });

  group('Oracle', () {
    const d = OracleDialect();

    test('limits the Data tab query with FETCH FIRST', () {
      expect(
        buildSelectSql(d, 'HR', 'EMPLOYEES', limit: 10),
        'SELECT * FROM "HR"."EMPLOYEES" FETCH FIRST 10 ROWS ONLY',
      );
    });

    test('converts dates and numbers explicitly', () {
      final date = DateTime(2024, 3, 5, 14, 7, 9);
      final text = d.editText(date, 'DATE')!;
      expect(text, '2024-03-05 14:07:09');
      expect(
        d.typedLiteral(text, 'DATE'),
        "TO_DATE('2024-03-05 14:07:09', 'YYYY-MM-DD HH24:MI:SS')",
      );
      expect(
        d.typedLiteral('2024-03-05 14:07:09.000001', 'TIMESTAMP(6)'),
        "TO_TIMESTAMP('2024-03-05 14:07:09.000001', "
        "'YYYY-MM-DD HH24:MI:SS.FF')",
      );
      expect(d.typedLiteral('1.5', 'NUMBER(10,2)'), '1.5');
      expect(d.typedLiteral('abc', 'NUMBER'), "'abc'");
      expect(d.typedLiteral('0A', 'RAW(16)'), "HEXTORAW('0A')");
    });
  });

  test('connection URIs', () {
    final mssql = parseConnectionUri(
      'sqlserver://sa:pw@db.example.com:1433/shop?encrypt=true'
      '&trustServerCertificate=true',
    );
    expect(mssql.engine, DatabaseEngine.sqlserver);
    expect(mssql.database, 'shop');
    expect(mssql.tlsMode, TlsMode.require);

    final oracle = parseConnectionUri('oracle://hr:pw@localhost:1521/FREEPDB1');
    expect(oracle.engine, DatabaseEngine.oracle);
    expect(oracle.database, 'FREEPDB1');
    expect(oracle.port, 1521);
  });

  test('default schemas', () {
    ConnectionConfig config(DatabaseEngine engine) => ConnectionConfig(
      id: 'x',
      name: 'x',
      engine: engine,
      host: 'h',
      port: 1,
      database: 'db',
      username: 'hr',
      tlsMode: TlsMode.disable,
      color: 0,
      savePassword: false,
    );
    expect(config(DatabaseEngine.sqlserver).defaultSchema, 'dbo');
    expect(config(DatabaseEngine.oracle).defaultSchema, 'HR');
  });
}
