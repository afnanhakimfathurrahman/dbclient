/// Recently used connections and scripts, for the home page. Saved in
/// preferences, newest first.
library;

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'providers.dart';
import 'workspace_tabs.dart';

/// A script file or saved query opened or saved in an editor.
class RecentScript {
  const RecentScript({
    required this.name,
    required this.connectionId,
    this.database,
    this.path,
    this.queryId,
  });

  final String name;
  final String connectionId;

  /// The MongoDB database, for MongoDB scripts.
  final String? database;

  /// Set for files.
  final String? path;

  /// Set for saved queries.
  final int? queryId;

  bool get isFile => path != null;

  bool sameAs(RecentScript other) => isFile
      ? path == other.path
      : queryId == other.queryId && other.queryId != null;

  Map<String, Object?> toJson() => {
    'name': name,
    'connectionId': connectionId,
    'database': ?database,
    'path': ?path,
    'queryId': ?queryId,
  };

  static RecentScript? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    final connectionId = json['connectionId'];
    if (name is! String || connectionId is! String) return null;
    final path = json['path'];
    final queryId = json['queryId'];
    if (path is! String? || queryId is! int?) return null;
    if (path == null && queryId == null) return null;
    final database = json['database'];
    return RecentScript(
      name: name,
      connectionId: connectionId,
      database: database is String ? database : null,
      path: path,
      queryId: queryId,
    );
  }
}

class Recents {
  const Recents({this.connectionIds = const [], this.scripts = const []});

  final List<String> connectionIds;
  final List<RecentScript> scripts;
}

class RecentsNotifier extends Notifier<Recents> {
  static const _connectionsKey = 'recents.connections';
  static const _scriptsKey = 'recents.scripts';
  static const max = 8;

  @override
  Recents build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    List<Object?> scripts;
    try {
      scripts = jsonDecode(prefs.getString(_scriptsKey) ?? '[]') as List;
    } on FormatException {
      scripts = const [];
    } on TypeError {
      scripts = const [];
    }
    return Recents(
      connectionIds: prefs.getStringList(_connectionsKey) ?? const [],
      scripts: [for (final s in scripts) ?RecentScript.fromJson(s)],
    );
  }

  void touchConnection(String id) {
    final ids = [id, ...state.connectionIds.where((e) => e != id)];
    _set(
      Recents(connectionIds: ids.take(max).toList(), scripts: state.scripts),
    );
  }

  /// Remembers [tab]'s file or saved query, if it has one.
  void touchScript(SavableScript tab) {
    if (!tab.isSaved) return;
    final script = RecentScript(
      name: tab.name,
      connectionId: tab.connectionId,
      database: tab is MongoEditorTab ? tab.database : null,
      path: tab.filePath,
      queryId: tab.filePath == null ? tab.savedQueryId : null,
    );
    final scripts = [script, ...state.scripts.where((s) => !s.sameAs(script))];
    _set(
      Recents(
        connectionIds: state.connectionIds,
        scripts: scripts.take(max).toList(),
      ),
    );
  }

  void removeScript(RecentScript script) => _set(
    Recents(
      connectionIds: state.connectionIds,
      scripts: [...state.scripts.where((s) => !s.sameAs(script))],
    ),
  );

  void _set(Recents recents) {
    state = recents;
    final prefs = ref.read(sharedPreferencesProvider);
    prefs.setStringList(_connectionsKey, recents.connectionIds);
    prefs.setString(
      _scriptsKey,
      jsonEncode([for (final s in recents.scripts) s.toJson()]),
    );
  }
}

final recentsProvider = NotifierProvider<RecentsNotifier, Recents>(
  RecentsNotifier.new,
);
