/// How the navigator groups saved connections, and which groups are
/// collapsed. Saved in preferences.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'providers.dart';

enum ConnectionGroupBy {
  none('None'),
  tag('Tag'),
  engine('Database type'),
  tagThenEngine('Tag, then database type');

  const ConnectionGroupBy(this.label);

  final String label;
}

class ConnectionGrouping {
  const ConnectionGrouping(this.groupBy, this.collapsed);

  final ConnectionGroupBy groupBy;

  /// Keys of collapsed groups.
  final Set<String> collapsed;
}

class ConnectionGroupingNotifier extends Notifier<ConnectionGrouping> {
  static const _groupByKey = 'navigator.groupBy';
  static const _collapsedKey = 'navigator.collapsedGroups';

  @override
  ConnectionGrouping build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    return ConnectionGrouping(
      ConnectionGroupBy.values.asNameMap()[prefs.getString(_groupByKey)] ??
          ConnectionGroupBy.tag,
      {...?prefs.getStringList(_collapsedKey)},
    );
  }

  void groupBy(ConnectionGroupBy value) {
    state = ConnectionGrouping(value, state.collapsed);
    ref.read(sharedPreferencesProvider).setString(_groupByKey, value.name);
  }

  void toggle(String key) {
    final collapsed = {...state.collapsed};
    if (!collapsed.remove(key)) collapsed.add(key);
    _setCollapsed(collapsed);
  }

  void collapseAll(Iterable<String> keys) => _setCollapsed({...keys});

  void expandAll() => _setCollapsed({});

  void _setCollapsed(Set<String> collapsed) {
    state = ConnectionGrouping(state.groupBy, collapsed);
    ref
        .read(sharedPreferencesProvider)
        .setStringList(_collapsedKey, collapsed.toList());
  }
}

final connectionGroupingProvider =
    NotifierProvider<ConnectionGroupingNotifier, ConnectionGrouping>(
      ConnectionGroupingNotifier.new,
    );
