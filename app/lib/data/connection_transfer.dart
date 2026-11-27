/// Importing and exporting saved connections: this app's own JSON format,
/// DBeaver (`data-sources.json` with `credentials-config.json`), MongoDB
/// Compass exports, and plain lists of connection URIs.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';
import 'package:uuid/uuid.dart';

import '../app/theme.dart';
import '../drivers/connection_uri.dart';
import '../drivers/driver.dart';

/// A connection read from an import file, with its password when the file
/// carried one.
class ImportedConnection {
  const ImportedConnection(this.config, {this.password});

  final ConnectionConfig config;
  final String? password;
}

class ConnectionImport {
  const ConnectionImport(this.connections, this.warnings);

  final List<ImportedConnection> connections;

  /// Things that could not be imported, or were imported only in part.
  final List<String> warnings;
}

/// A file picked for import.
class ImportFile {
  const ImportFile(this.name, this.bytes);

  final String name;
  final Uint8List bytes;
}

enum ConnectionExportFormat {
  native('DB Client', 'db-client-connections.json'),
  dbeaver('DBeaver', 'data-sources.json'),
  compass('MongoDB Compass', 'compass-connections.json');

  const ConnectionExportFormat(this.label, this.fileName);

  final String label;
  final String fileName;

  /// Whether the format can carry passwords in a form this app writes.
  bool get supportsPasswords => this != dbeaver;

  bool supports(DatabaseEngine engine) => switch (this) {
    native => true,
    // DBeaver Community has no MongoDB or Redis driver.
    dbeaver => _dbeaverDrivers.containsKey(engine),
    compass => engine == DatabaseEngine.mongodb,
  };
}

const _nativeFormat = 'db-client.connections';

/// Reads connections from [files], detecting each file's format. DBeaver's
/// `credentials-config.json` is applied to the `data-sources.json` picked
/// with it.
ConnectionImport parseConnectionFiles(List<ImportFile> files) {
  final out = <ImportedConnection>[];
  final warnings = <String>[];
  final dbeaverSources = <(String, Map<String, dynamic>)>[];
  Map<String, dynamic>? dbeaverCredentials;

  for (final file in files) {
    final text = _tryUtf8(file.bytes);
    final json = text == null ? null : _tryJson(text);
    if (json is Map<String, dynamic>) {
      if (json['format'] == _nativeFormat) {
        out.addAll(_parseNative(json, warnings));
      } else if (json['connections'] is Map) {
        dbeaverSources.add((file.name, json));
      } else if (json['type'] == 'Compass Connections' ||
          json['connectionOptions'] is Map) {
        out.addAll(_parseCompass(json, warnings));
      } else if (_looksLikeDbeaverCredentials(json)) {
        dbeaverCredentials = json;
      } else {
        warnings.add('${file.name}: unrecognized JSON file');
      }
      continue;
    }
    if (json == null && text != null) {
      final uris = _parseUriLines(text, file.name, warnings);
      if (uris != null) {
        out.addAll(uris);
        continue;
      }
    }
    final credentials = decryptDbeaverCredentials(file.bytes);
    if (credentials != null) {
      dbeaverCredentials = credentials;
    } else {
      warnings.add('${file.name}: unrecognized file');
    }
  }

  if (dbeaverSources.isEmpty && dbeaverCredentials != null) {
    warnings.add(
      'DBeaver credentials were picked without data-sources.json; '
      'select both files together',
    );
  }
  for (final (name, json) in dbeaverSources) {
    out.addAll(_parseDbeaver(name, json, dbeaverCredentials, warnings));
  }
  return ConnectionImport(out, warnings);
}

String? _tryUtf8(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}

Object? _tryJson(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

ConnectionConfig _config({
  required DatabaseEngine engine,
  required String name,
  required String host,
  int? port,
  String? database,
  String? username,
  TlsMode? tlsMode,
  int? color,
  Map<String, String> options = const {},
}) {
  final tls = tlsMode ?? TlsMode.disable;
  return ConnectionConfig(
    id: const Uuid().v4(),
    name: name.trim().isEmpty ? host : name.trim(),
    engine: engine,
    host: host,
    port: port ?? engine.portFor(tls: tls != TlsMode.disable),
    database: database ?? engine.defaultDatabase,
    username: username ?? '',
    tlsMode: tls,
    color: color ?? connectionColors.first,
    savePassword: true,
    options: options,
  );
}

ImportedConnection _fromUri(String uri, {String? name, int? color}) {
  final p = parseConnectionUri(uri);
  return ImportedConnection(
    _config(
      engine: p.engine,
      name: name ?? p.host,
      host: p.host,
      port: p.port,
      database: p.database,
      username: p.username,
      tlsMode: p.tlsMode,
      color: color,
      options: p.options,
    ),
    password: p.password,
  );
}

/// One URI per line (blank lines and `#` comments skipped), or null if the
/// text has no URIs at all.
List<ImportedConnection>? _parseUriLines(
  String text,
  String fileName,
  List<String> warnings,
) {
  final lines = [
    for (final line in const LineSplitter().convert(text))
      if (line.trim().isNotEmpty && !line.trim().startsWith('#')) line.trim(),
  ];
  if (lines.isEmpty || !lines.any((l) => l.contains('://'))) return null;
  final out = <ImportedConnection>[];
  for (final line in lines) {
    try {
      out.add(_fromUri(line));
    } on FormatException catch (e) {
      warnings.add('$fileName: ${e.message}');
    }
  }
  return out;
}

// --- This app's format -----------------------------------------------------

/// Serializes [connections] in this app's format. Passwords are written in
/// plain text when given.
String exportNative(List<(ConnectionConfig, String?)> connections) {
  return const JsonEncoder.withIndent('  ').convert({
    'format': _nativeFormat,
    'version': 1,
    'connections': [
      for (final (c, password) in connections)
        {
          'name': c.name,
          'engine': c.engine.name,
          'host': c.host,
          'port': c.port,
          'database': c.database,
          'username': c.username,
          'tlsMode': c.tlsMode.name,
          'color': c.color,
          'savePassword': c.savePassword,
          if (c.options.isNotEmpty) 'options': c.options,
          'password': ?password,
        },
    ],
  });
}

List<ImportedConnection> _parseNative(
  Map<String, dynamic> json,
  List<String> warnings,
) {
  final out = <ImportedConnection>[];
  for (final item in json['connections'] as List? ?? const []) {
    if (item is! Map) continue;
    final name = '${item['name'] ?? ''}';
    final engine = DatabaseEngine.values.asNameMap()[item['engine']];
    final host = item['host'];
    if (engine == null || host is! String || host.isEmpty) {
      warnings.add('Skipped "$name": unknown engine or missing host');
      continue;
    }
    final options = item['options'];
    final config = _config(
      engine: engine,
      name: name,
      host: host,
      port: _int(item['port']),
      database: item['database'] as String?,
      username: item['username'] as String?,
      tlsMode: TlsMode.values.asNameMap()[item['tlsMode']],
      color: _int(item['color']),
      options: options is Map
          ? options.map((k, v) => MapEntry('$k', '$v'))
          : const {},
    );
    out.add(
      ImportedConnection(
        config.copyWith(savePassword: item['savePassword'] != false),
        password: item['password'] as String?,
      ),
    );
  }
  return out;
}

int? _int(Object? v) => v is int ? v : int.tryParse('${v ?? ''}');

// --- MongoDB Compass -------------------------------------------------------

/// Compass favorite colors, roughly matched to the app's tags.
const _compassColors = {
  'color1': 0xFF23D18B, // green
  'color2': 0xFF007ACC, // blue
  'color3': 0xFFCCA700, // yellow
  'color4': 0xFFF14C4C, // red
  'color8': 0xFFC586C0, // purple
  'color9': 0xFF858585, // grey
};

List<ImportedConnection> _parseCompass(
  Map<String, dynamic> json,
  List<String> warnings,
) {
  final items = json['connectionOptions'] is Map
      ? [json]
      : json['connections'] as List? ?? const [];
  final out = <ImportedConnection>[];
  for (final item in items) {
    if (item is! Map) continue;
    final favorite = item['favorite'];
    final name = favorite is Map ? favorite['name'] as String? : null;
    final color = favorite is Map ? _compassColors[favorite['color']] : null;
    final uri = (item['connectionOptions'] as Map?)?['connectionString'];
    if (uri is! String) {
      warnings.add('Skipped Compass connection "${name ?? item['id']}"');
      continue;
    }
    try {
      out.add(_fromUri(uri, name: name, color: color));
    } on FormatException catch (e) {
      warnings.add('Skipped "${name ?? uri}": ${e.message}');
      continue;
    }
    if (item['connectionSecrets'] != null) {
      warnings.add(
        '"${name ?? uri}": passwords encrypted with a Compass passphrase '
        'are not imported',
      );
    }
  }
  return out;
}

/// Serializes MongoDB [connections] in the format of Compass's
/// "Export connections".
String exportCompass(List<(ConnectionConfig, String?)> connections) {
  String? colorOf(int color) {
    for (final e in _compassColors.entries) {
      if (e.value == color) return e.key;
    }
    return null;
  }

  return const JsonEncoder.withIndent('  ').convert({
    'type': 'Compass Connections',
    'version': {r'$numberInt': '1'},
    'connections': [
      for (final (c, password) in connections)
        if (c.engine == DatabaseEngine.mongodb)
          {
            'id': c.id,
            'connectionOptions': {
              'connectionString': buildMongoUri(c, password: password),
            },
            'favorite': {'name': c.name, 'color': ?colorOf(c.color)},
          },
    ],
  });
}

/// The MongoDB connection string for [c].
String buildMongoUri(ConnectionConfig c, {String? password}) {
  final srv = c.options['srv'] == 'true';
  final auth = c.username.isEmpty
      ? ''
      : '${Uri.encodeComponent(c.username)}'
            '${password == null || password.isEmpty ? '' : ':${Uri.encodeComponent(password)}'}@';
  final hosts = srv || c.host.contains(',') ? c.host : '${c.host}:${c.port}';
  final query = <String>[
    if (c.options['authSource'] case final s? when s.isNotEmpty)
      'authSource=${Uri.encodeQueryComponent(s)}',
    if (c.tlsMode == TlsMode.disable && srv) 'tls=false',
    if (c.tlsMode != TlsMode.disable && !srv) 'tls=true',
    if (c.tlsMode == TlsMode.require) 'tlsAllowInvalidCertificates=true',
    if (c.options['params'] case final p? when p.isNotEmpty) p,
  ];
  return '${srv ? 'mongodb+srv' : 'mongodb'}://$auth$hosts/'
      '${Uri.encodeComponent(c.database)}'
      '${query.isEmpty ? '' : '?${query.join('&')}'}';
}

// --- DBeaver ---------------------------------------------------------------

/// DBeaver provider and driver ids per engine.
const _dbeaverDrivers = {
  DatabaseEngine.postgres: ('postgresql', 'postgres-jdbc'),
  DatabaseEngine.mysql: ('mysql', 'mysql8'),
  DatabaseEngine.clickhouse: ('clickhouse', 'com_clickhouse'),
  DatabaseEngine.sqlserver: ('sqlserver', 'microsoft'),
  DatabaseEngine.oracle: ('oracle', 'oracle_thin'),
};

/// DBeaver connection types, matched to the app's color tags.
const _dbeaverTypes = {
  'dev': 0xFF007ACC,
  'test': 0xFF23D18B,
  'prod': 0xFFF14C4C,
};

DatabaseEngine? _dbeaverEngine(String provider, String driver) {
  final p = provider.toLowerCase();
  final d = driver.toLowerCase();
  if (p.contains('clickhouse') || d.contains('clickhouse')) {
    return DatabaseEngine.clickhouse;
  }
  if (p == 'postgresql' || d.startsWith('postgres')) {
    return DatabaseEngine.postgres;
  }
  if (p == 'mysql' || d.contains('mysql') || d.contains('maria')) {
    return DatabaseEngine.mysql;
  }
  if (p == 'sqlserver' || d.contains('sqlserver') || d == 'microsoft') {
    return DatabaseEngine.sqlserver;
  }
  if (p == 'oracle' || d.startsWith('oracle')) return DatabaseEngine.oracle;
  if (p.contains('mongo') || d.contains('mongo')) return DatabaseEngine.mongodb;
  if (p.contains('redis') || d.contains('redis')) return DatabaseEngine.redis;
  return null;
}

/// DBeaver encrypts `credentials-config.json` with AES-128-CBC and this
/// fixed key, with the IV in the first 16 bytes.
final _dbeaverKey = Uint8List.fromList([
  0xba, 0xbb, 0x4a, 0x9f, 0x77, 0x4a, 0xb8, 0x53, //
  0xc9, 0x6c, 0x2d, 0x65, 0x3d, 0xfe, 0x54, 0x4a,
]);

/// Decrypts DBeaver's `credentials-config.json`, or returns null if
/// [bytes] is not one.
Map<String, dynamic>? decryptDbeaverCredentials(Uint8List bytes) {
  if (bytes.length < 32 || bytes.length % 16 != 0) return null;
  try {
    final cipher = PaddedBlockCipherImpl(
      PKCS7Padding(),
      CBCBlockCipher(AESEngine()),
    )..init(
        false,
        PaddedBlockCipherParameters(
          ParametersWithIV(
            KeyParameter(_dbeaverKey),
            Uint8List.sublistView(bytes, 0, 16),
          ),
          null,
        ),
      );
    final plain = cipher.process(Uint8List.sublistView(bytes, 16));
    final json = jsonDecode(utf8.decode(plain));
    return json is Map<String, dynamic> && _looksLikeDbeaverCredentials(json)
        ? json
        : null;
  } on Object {
    return null;
  }
}

/// Encrypts [json] the way DBeaver stores `credentials-config.json`; for
/// tests.
Uint8List encryptDbeaverCredentials(Object json, Uint8List iv) {
  final cipher = PaddedBlockCipherImpl(
    PKCS7Padding(),
    CBCBlockCipher(AESEngine()),
  )..init(
      true,
      PaddedBlockCipherParameters(
        ParametersWithIV(KeyParameter(_dbeaverKey), iv),
        null,
      ),
    );
  final data = cipher.process(utf8.encode(jsonEncode(json)));
  return Uint8List.fromList([...iv, ...data]);
}

bool _looksLikeDbeaverCredentials(Map<String, dynamic> json) =>
    json.isNotEmpty &&
    json.values.every((v) => v is Map && v.containsKey('#connection'));

List<ImportedConnection> _parseDbeaver(
  String fileName,
  Map<String, dynamic> json,
  Map<String, dynamic>? credentials,
  List<String> warnings,
) {
  final out = <ImportedConnection>[];
  var missingCredentials = false;
  for (final MapEntry(key: id, value: item)
      in (json['connections'] as Map).entries) {
    if (item is! Map) continue;
    final name = '${item['name'] ?? id}';
    final engine = _dbeaverEngine(
      '${item['provider'] ?? ''}',
      '${item['driver'] ?? ''}',
    );
    if (engine == null) {
      warnings.add(
        'Skipped "$name": unsupported DBeaver driver '
        '${item['provider']}/${item['driver']}',
      );
      continue;
    }
    final conf = item['configuration'] as Map? ?? const {};
    final secret = (credentials?[id] as Map?)?['#connection'] as Map?;
    final username = (secret?['user'] ?? conf['user']) as String?;
    final password = (secret?['password'] ?? conf['password']) as String?;
    if (username == null && credentials == null) missingCredentials = true;

    var host = conf['host'] as String?;
    var port = _int(conf['port']);
    var database = conf['database'] as String?;
    var tls = _dbeaverTls(engine, conf);
    if ((host == null || host.isEmpty) && conf['url'] is String) {
      final fromUrl = _parseJdbcUrl(engine, conf['url'] as String);
      if (fromUrl != null) {
        host = fromUrl.host;
        port ??= fromUrl.port;
        if (database == null || database.isEmpty) database = fromUrl.database;
        tls ??= fromUrl.tlsMode;
      }
    }
    if (host == null || host.isEmpty) {
      warnings.add('Skipped "$name": no host in its DBeaver settings');
      continue;
    }
    if (_enabledHandler(conf, (k) => k.contains('ssh')) != null) {
      warnings.add('"$name": SSH tunnel settings are not imported');
    }
    out.add(
      ImportedConnection(
        _config(
          engine: engine,
          name: name,
          host: host,
          port: port,
          database: database == null || database.isEmpty
              ? (engine.databaseOptional ? '' : null)
              : database,
          username: username,
          tlsMode: tls,
          color: _dbeaverTypes[conf['type']],
        ).copyWith(savePassword: item['save-password'] != false),
        password: password,
      ),
    );
  }
  if (missingCredentials) {
    warnings.add(
      '$fileName: usernames and passwords are in DBeaver\'s '
      'credentials-config.json; pick it together with data-sources.json '
      'to import them',
    );
  }
  return out;
}

Map? _enabledHandler(Map conf, bool Function(String key) test) {
  final handlers = conf['handlers'];
  if (handlers is! Map) return null;
  for (final MapEntry(:key, :value) in handlers.entries) {
    if (value is Map && value['enabled'] == true && test('$key')) return value;
  }
  return null;
}

TlsMode? _dbeaverTls(DatabaseEngine engine, Map conf) {
  final ssl = _enabledHandler(conf, (k) => k.contains('ssl'));
  if (ssl != null) {
    final props = ssl['properties'] as Map? ?? const {};
    final mode = '${props['sslMode'] ?? props['ssl.mode'] ?? ''}'
        .toLowerCase();
    if (const ['disable', 'allow', 'prefer'].contains(mode)) {
      return TlsMode.disable;
    }
    if (mode.startsWith('verify') || props['ssl.verify.server'] == 'true') {
      return TlsMode.verifyFull;
    }
    return TlsMode.require;
  }
  final props = conf['properties'] as Map? ?? const {};
  if (engine == DatabaseEngine.sqlserver && '${props['encrypt']}' == 'true') {
    return '${props['trustServerCertificate']}' == 'true'
        ? TlsMode.require
        : TlsMode.verifyFull;
  }
  if (engine == DatabaseEngine.clickhouse && '${props['ssl']}' == 'true') {
    return TlsMode.verifyFull;
  }
  return null;
}

/// Reads host, port and database from a JDBC URL.
ParsedConnectionUri? _parseJdbcUrl(DatabaseEngine engine, String url) {
  final rest = url.replaceFirst(RegExp('^jdbc:', caseSensitive: false), '');
  switch (engine) {
    case DatabaseEngine.sqlserver:
      // sqlserver://host[\instance][:port][;databaseName=db;...]
      final m = RegExp(
        r'^sqlserver://([^:;/\\]+)(?:\\[^:;]*)?(?::(\d+))?(.*)$',
        caseSensitive: false,
      ).firstMatch(rest);
      if (m == null) return null;
      final props = {
        for (final part in m.group(3)!.split(';'))
          if (part.contains('='))
            part.split('=').first.toLowerCase(): part.split('=').skip(1).join(
              '=',
            ),
      };
      return ParsedConnectionUri(
        engine: engine,
        host: m.group(1)!,
        port: int.tryParse(m.group(2) ?? ''),
        database: props['databasename'] ?? props['database'],
      );
    case DatabaseEngine.oracle:
      // oracle:thin:@//host:port/service or oracle:thin:@host:port:SID
      final m = RegExp(
        r'^oracle:thin:@(?://)?([^:/]+)(?::(\d+))?[:/]([^?]+)',
        caseSensitive: false,
      ).firstMatch(rest);
      if (m == null) return null;
      return ParsedConnectionUri(
        engine: engine,
        host: m.group(1)!,
        port: int.tryParse(m.group(2) ?? ''),
        database: m.group(3),
      );
    default:
      try {
        final p = parseConnectionUri(
          rest.replaceFirst(RegExp('^ch://'), 'clickhouse://'),
        );
        return p.engine == engine ? p : null;
      } on FormatException {
        return null;
      }
  }
}

/// Serializes [connections] as DBeaver's `data-sources.json`. Engines
/// DBeaver Community has no driver for are left out; credentials are not
/// written.
String exportDbeaver(List<ConnectionConfig> connections) {
  final out = <String, Object>{};
  for (final c in connections) {
    final ids = _dbeaverDrivers[c.engine];
    if (ids == null) continue;
    final (provider, driver) = ids;
    final tls = c.tlsMode != TlsMode.disable;
    final verify = c.tlsMode == TlsMode.verifyFull;
    final hostPort = '${c.host}:${c.port}';
    out['$driver-${c.id}'] = {
      'provider': provider,
      'driver': driver,
      'name': c.name,
      'save-password': c.savePassword,
      'configuration': {
        'host': c.host,
        'port': '${c.port}',
        'database': c.database,
        'url': switch (c.engine) {
          DatabaseEngine.sqlserver =>
            'jdbc:sqlserver://$hostPort'
                '${c.database.isEmpty ? '' : ';databaseName=${c.database}'}',
          DatabaseEngine.oracle => 'jdbc:oracle:thin:@//$hostPort/${c.database}',
          _ => 'jdbc:$provider://$hostPort/${c.database}',
        },
        'configurationType': 'MANUAL',
        'type': switch (connectionColorLabels[c.color]) {
          'Production' => 'prod',
          'Testing' => 'test',
          _ => 'dev',
        },
        if (c.username.isNotEmpty) 'user': c.username,
        'auth-model': 'native',
        if (c.engine == DatabaseEngine.oracle)
          'provider-properties': {'@dbeaver-sid-service@': 'SERVICE'},
        if (tls && c.engine == DatabaseEngine.sqlserver)
          'properties': {
            'encrypt': 'true',
            'trustServerCertificate': '${!verify}',
          },
        if (tls && c.engine == DatabaseEngine.clickhouse)
          'properties': {'ssl': 'true'},
        if (tls && c.engine == DatabaseEngine.postgres)
          'handlers': {
            'postgre_ssl': {
              'type': 'CONFIG',
              'enabled': true,
              'properties': {'sslMode': verify ? 'verify-full' : 'require'},
            },
          },
        if (tls && c.engine == DatabaseEngine.mysql)
          'handlers': {
            'mysql_ssl': {
              'type': 'CONFIG',
              'enabled': true,
              'properties': {
                'ssl.require': 'true',
                'ssl.verify.server': '$verify',
              },
            },
          },
      },
    };
  }
  return const JsonEncoder.withIndent('\t').convert({
    'folders': <String, Object>{},
    'connections': out,
  });
}
