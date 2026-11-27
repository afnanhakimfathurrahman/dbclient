import 'dart:convert';
import 'dart:typed_data';

import 'package:db_client/data/connection_transfer.dart';
import 'package:db_client/drivers/driver.dart';
import 'package:flutter_test/flutter_test.dart';

ImportFile _json(String name, Object json) =>
    ImportFile(name, Uint8List.fromList(utf8.encode(jsonEncode(json))));

const _pg = ConnectionConfig(
  id: 'a1',
  name: 'Shop',
  engine: DatabaseEngine.postgres,
  host: 'db.example.com',
  port: 6543,
  database: 'shop',
  username: 'app',
  tlsMode: TlsMode.require,
  color: 0xFFF14C4C,
  savePassword: true,
);

const _mongo = ConnectionConfig(
  id: 'm1',
  name: 'Atlas',
  engine: DatabaseEngine.mongodb,
  host: 'cluster0.abc.mongodb.net',
  port: 27017,
  database: 'app',
  username: 'me',
  tlsMode: TlsMode.verifyFull,
  color: 0xFF007ACC,
  savePassword: true,
  options: {'srv': 'true', 'authSource': 'admin', 'params': 'w=majority'},
);

void main() {
  test('native export round-trips, with passwords', () {
    final text = exportNative([(_pg, 'p@ss'), (_mongo, null)]);
    final result = parseConnectionFiles([
      ImportFile('c.json', Uint8List.fromList(utf8.encode(text))),
    ]);
    expect(result.warnings, isEmpty);
    expect(result.connections, hasLength(2));
    final pg = result.connections[0];
    expect(pg.config.id, isNot(_pg.id));
    expect(pg.config.name, 'Shop');
    expect(pg.config.engine, DatabaseEngine.postgres);
    expect(pg.config.port, 6543);
    expect(pg.config.tlsMode, TlsMode.require);
    expect(pg.config.color, 0xFFF14C4C);
    expect(pg.password, 'p@ss');
    expect(result.connections[1].config.options, _mongo.options);
    expect(result.connections[1].password, isNull);
  });

  test('DBeaver data-sources with encrypted credentials', () {
    final sources = _json('data-sources.json', {
      'folders': {},
      'connections': {
        'postgres-jdbc-1': {
          'provider': 'postgresql',
          'driver': 'postgres-jdbc',
          'name': 'Prod PG',
          'save-password': true,
          'configuration': {
            'host': 'pg.internal',
            'port': '5433',
            'database': 'sales',
            'type': 'prod',
            'handlers': {
              'postgre_ssl': {
                'enabled': true,
                'properties': {'sslMode': 'verify-full'},
              },
              'ssh_tunnel': {'enabled': true},
            },
          },
        },
        'microsoft-2': {
          'provider': 'sqlserver',
          'driver': 'microsoft',
          'name': 'MSSQL by URL',
          'configuration': {
            'url': 'jdbc:sqlserver://mssql.local:1444;databaseName=hr',
            'configurationType': 'URL',
          },
        },
        'sqlite-3': {
          'provider': 'generic',
          'driver': 'sqlite_jdbc',
          'name': 'Local file',
          'configuration': {'database': '/tmp/x.db'},
        },
      },
    });
    final credentials = ImportFile(
      'credentials-config.json',
      encryptDbeaverCredentials({
        'postgres-jdbc-1': {
          '#connection': {'user': 'admin', 'password': 's3cret'},
        },
      }, Uint8List(16)),
    );

    final result = parseConnectionFiles([credentials, sources]);
    expect(result.connections, hasLength(2));
    final pg = result.connections[0];
    expect(pg.config.engine, DatabaseEngine.postgres);
    expect(pg.config.host, 'pg.internal');
    expect(pg.config.port, 5433);
    expect(pg.config.database, 'sales');
    expect(pg.config.username, 'admin');
    expect(pg.password, 's3cret');
    expect(pg.config.tlsMode, TlsMode.verifyFull);
    expect(pg.config.color, 0xFFF14C4C);

    final ms = result.connections[1].config;
    expect(ms.engine, DatabaseEngine.sqlserver);
    expect(ms.host, 'mssql.local');
    expect(ms.port, 1444);
    expect(ms.database, 'hr');

    expect(result.warnings, contains(contains('SSH tunnel')));
    expect(result.warnings, contains(contains('Local file')));
  });

  test('DBeaver without credentials warns', () {
    final result = parseConnectionFiles([
      _json('data-sources.json', {
        'connections': {
          'mysql8-1': {
            'provider': 'mysql',
            'driver': 'mysql8',
            'name': 'My',
            'configuration': {'host': 'h', 'port': '3306'},
          },
        },
      }),
    ]);
    expect(result.connections.single.config.engine, DatabaseEngine.mysql);
    expect(result.connections.single.config.database, '');
    expect(result.warnings.single, contains('credentials-config.json'));
  });

  test('DBeaver export reads back', () {
    final text = exportDbeaver([_pg, _mongo]);
    final json = jsonDecode(text) as Map<String, dynamic>;
    expect((json['connections'] as Map).keys, ['postgres-jdbc-a1']);
    final result = parseConnectionFiles([
      ImportFile('data-sources.json', Uint8List.fromList(utf8.encode(text))),
    ]);
    final c = result.connections.single.config;
    expect(c.host, _pg.host);
    expect(c.port, _pg.port);
    expect(c.database, _pg.database);
    expect(c.username, _pg.username);
    expect(c.tlsMode, TlsMode.require);
    expect(c.color, 0xFFF14C4C);
  });

  test('Compass export and import', () {
    final result = parseConnectionFiles([
      _json('compass.json', {
        'type': 'Compass Connections',
        'version': {r'$numberInt': '1'},
        'connections': [
          {
            'id': 'x',
            'connectionOptions': {
              'connectionString':
                  'mongodb://u:p%40w@localhost:27018/?authSource=admin',
            },
            'favorite': {'name': 'Local', 'color': 'color1'},
          },
          {
            'id': 'y',
            'connectionOptions': {
              'connectionString': 'mongodb+srv://me@c.example.net/',
            },
            'connectionSecrets': 'AAAA',
          },
        ],
      }),
    ]);
    expect(result.connections, hasLength(2));
    final local = result.connections[0];
    expect(local.config.name, 'Local');
    expect(local.config.port, 27018);
    expect(local.config.username, 'u');
    expect(local.password, 'p@w');
    expect(local.config.options['authSource'], 'admin');
    expect(local.config.color, 0xFF23D18B);
    expect(result.connections[1].config.name, 'c.example.net');
    expect(result.warnings.single, contains('passphrase'));

    final exported = exportCompass([(_mongo, 'pw'), (_pg, null)]);
    final back = parseConnectionFiles([
      ImportFile('c.json', Uint8List.fromList(utf8.encode(exported))),
    ]);
    final atlas = back.connections.single;
    expect(atlas.config.name, 'Atlas');
    expect(atlas.config.host, _mongo.host);
    expect(atlas.config.tlsMode, TlsMode.verifyFull);
    expect(atlas.config.options, _mongo.options);
    expect(atlas.password, 'pw');
  });

  test('buildMongoUri for a plain host with relaxed TLS', () {
    final c = _mongo.copyWith(
      host: 'localhost',
      tlsMode: TlsMode.require,
      options: const {},
    );
    expect(
      buildMongoUri(c, password: 'a/b'),
      'mongodb://me:a%2Fb@localhost:27017/app'
      '?tls=true&tlsAllowInvalidCertificates=true',
    );
  });

  test('a list of URIs, one per line', () {
    final result = parseConnectionFiles([
      ImportFile(
        'list.txt',
        Uint8List.fromList(
          utf8.encode(
            '# my servers\n'
            'postgresql://a@h1/db\n'
            '\n'
            'redis://h2:6380/2\n'
            'ftp://nope\n',
          ),
        ),
      ),
    ]);
    expect(result.connections.map((c) => c.config.engine), [
      DatabaseEngine.postgres,
      DatabaseEngine.redis,
    ]);
    expect(result.connections[1].config.database, '2');
    expect(result.warnings.single, contains('Unsupported scheme'));
  });

  test('unrecognized files are reported', () {
    final result = parseConnectionFiles([
      _json('x.json', {'hello': 1}),
      ImportFile('bin', Uint8List.fromList([0xff, 0xfe, 0x00])),
    ]);
    expect(result.connections, isEmpty);
    expect(result.warnings, hasLength(2));
  });
}
