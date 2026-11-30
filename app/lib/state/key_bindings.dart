/// Keyboard shortcuts the user can change, saved in preferences.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'providers.dart';

bool get _isMac => defaultTargetPlatform == TargetPlatform.macOS;

/// A key with modifiers. [primary] is Ctrl, or Cmd on macOS; both are
/// bound, so either works everywhere.
@immutable
class KeyBinding {
  const KeyBinding(
    this.key, {
    this.primary = false,
    this.shift = false,
    this.alt = false,
  });

  final LogicalKeyboardKey key;
  final bool primary;
  final bool shift;
  final bool alt;

  List<SingleActivator> get activators => [
    if (primary) ...[
      SingleActivator(key, control: true, shift: shift, alt: alt),
      SingleActivator(key, meta: true, shift: shift, alt: alt),
    ] else
      SingleActivator(key, shift: shift, alt: alt),
  ];

  String get label {
    final name = switch (key) {
      LogicalKeyboardKey.enter ||
      LogicalKeyboardKey.numpadEnter => _isMac ? '↵' : 'Enter',
      LogicalKeyboardKey.space => 'Space',
      _ => key.keyLabel.length == 1 ? key.keyLabel.toUpperCase() : key.keyLabel,
    };
    if (_isMac) {
      return '${primary ? '⌘' : ''}${shift ? '⇧' : ''}${alt ? '⌥' : ''}$name';
    }
    return [
      if (primary) 'Ctrl',
      if (shift) 'Shift',
      if (alt) 'Alt',
      name,
    ].join('+');
  }

  String encode() => [
    if (primary) 'primary',
    if (shift) 'shift',
    if (alt) 'alt',
    '${key.keyId}',
  ].join('+');

  static KeyBinding? decode(String? text) {
    if (text == null) return null;
    final parts = text.split('+');
    final id = int.tryParse(parts.last);
    final key = id == null ? null : LogicalKeyboardKey.findKeyByKeyId(id);
    if (key == null) return null;
    return KeyBinding(
      key,
      primary: parts.contains('primary'),
      shift: parts.contains('shift'),
      alt: parts.contains('alt'),
    );
  }

  /// The binding for a key press, or null for a lone modifier.
  static KeyBinding? fromEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return null;
    final key = event.logicalKey;
    if (_modifierKeys.contains(key)) return null;
    final keyboard = HardwareKeyboard.instance;
    return KeyBinding(
      key,
      primary: keyboard.isControlPressed || keyboard.isMetaPressed,
      shift: keyboard.isShiftPressed,
      alt: keyboard.isAltPressed,
    );
  }

  /// Without Ctrl/Cmd or Alt, only function keys may be shortcuts; other
  /// keys are needed for typing.
  bool get isUsable => primary || alt || _functionKeys.contains(key);

  @override
  bool operator ==(Object other) =>
      other is KeyBinding &&
      other.key == key &&
      other.primary == primary &&
      other.shift == shift &&
      other.alt == alt;

  @override
  int get hashCode => Object.hash(key, primary, shift, alt);
}

final _modifierKeys = {
  LogicalKeyboardKey.control,
  LogicalKeyboardKey.controlLeft,
  LogicalKeyboardKey.controlRight,
  LogicalKeyboardKey.meta,
  LogicalKeyboardKey.metaLeft,
  LogicalKeyboardKey.metaRight,
  LogicalKeyboardKey.shift,
  LogicalKeyboardKey.shiftLeft,
  LogicalKeyboardKey.shiftRight,
  LogicalKeyboardKey.alt,
  LogicalKeyboardKey.altLeft,
  LogicalKeyboardKey.altRight,
  LogicalKeyboardKey.capsLock,
  LogicalKeyboardKey.fn,
};

final _functionKeys = {
  LogicalKeyboardKey.f1,
  LogicalKeyboardKey.f2,
  LogicalKeyboardKey.f3,
  LogicalKeyboardKey.f4,
  LogicalKeyboardKey.f5,
  LogicalKeyboardKey.f6,
  LogicalKeyboardKey.f7,
  LogicalKeyboardKey.f8,
  LogicalKeyboardKey.f9,
  LogicalKeyboardKey.f10,
  LogicalKeyboardKey.f11,
  LogicalKeyboardKey.f12,
};

/// Actions whose shortcut the user can change.
enum AppShortcut {
  commandPalette(
    'Command palette',
    KeyBinding(LogicalKeyboardKey.keyK, primary: true),
  ),
  newQuery('New SQL query', KeyBinding(LogicalKeyboardKey.keyN, primary: true)),
  openFile('Open file', KeyBinding(LogicalKeyboardKey.keyO, primary: true)),
  toggleNavigator(
    'Show or hide connections',
    KeyBinding(LogicalKeyboardKey.keyB, primary: true),
  ),
  save('Save', KeyBinding(LogicalKeyboardKey.keyS, primary: true)),
  runStatement(
    'Run statement',
    KeyBinding(LogicalKeyboardKey.enter, primary: true),
  ),
  runScript(
    'Run script',
    KeyBinding(LogicalKeyboardKey.enter, primary: true, shift: true),
  ),
  format(
    'Format code',
    KeyBinding(LogicalKeyboardKey.keyF, shift: true, alt: true),
  );

  const AppShortcut(this.label, this.defaultBinding);

  final String label;
  final KeyBinding defaultBinding;
}

/// Shortcuts built into the editor and results grid, which can't be
/// changed: (label, keys).
List<(String, String)> get fixedShortcuts => [
  ('Find', _isMac ? '⌘F' : 'Ctrl+F'),
  ('Replace', _isMac ? '⌘⌥F' : 'Ctrl+H'),
  ('Toggle comment', _isMac ? '⌘/' : 'Ctrl+/'),
  ('Copy cell', _isMac ? '⌘C' : 'Ctrl+C'),
  ('Cancel query', 'Esc'),
];

class KeyBindings {
  const KeyBindings(this._custom);

  final Map<AppShortcut, KeyBinding> _custom;

  KeyBinding operator [](AppShortcut s) => _custom[s] ?? s.defaultBinding;

  bool isCustom(AppShortcut s) => _custom.containsKey(s);

  String label(AppShortcut s) => this[s].label;

  /// The action already using [binding], other than [except].
  AppShortcut? conflict(KeyBinding binding, {AppShortcut? except}) {
    for (final s in AppShortcut.values) {
      if (s != except && this[s] == binding) return s;
    }
    return null;
  }

  /// A [Shortcuts] map sending each action's keys to its intent.
  Map<ShortcutActivator, Intent> intents(Map<AppShortcut, Intent> actions) => {
    for (final e in actions.entries)
      for (final a in this[e.key].activators) a: e.value,
  };

  /// A [CallbackShortcuts] map running each action's callback.
  Map<ShortcutActivator, VoidCallback> callbacks(
    Map<AppShortcut, VoidCallback> actions,
  ) => {
    for (final e in actions.entries)
      for (final a in this[e.key].activators) a: e.value,
  };
}

class KeyBindingsNotifier extends Notifier<KeyBindings> {
  static String _key(AppShortcut s) => 'shortcut.${s.name}';

  @override
  KeyBindings build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    return KeyBindings({
      for (final s in AppShortcut.values)
        s: ?KeyBinding.decode(prefs.getString(_key(s))),
    });
  }

  void set(AppShortcut s, KeyBinding binding) {
    if (binding == s.defaultBinding) return reset(s);
    state = KeyBindings({...state._custom, s: binding});
    ref.read(sharedPreferencesProvider).setString(_key(s), binding.encode());
  }

  void reset(AppShortcut s) {
    state = KeyBindings({...state._custom}..remove(s));
    ref.read(sharedPreferencesProvider).remove(_key(s));
  }

  void resetAll() {
    for (final s in AppShortcut.values) {
      ref.read(sharedPreferencesProvider).remove(_key(s));
    }
    state = const KeyBindings({});
  }
}

final keyBindingsProvider = NotifierProvider<KeyBindingsNotifier, KeyBindings>(
  KeyBindingsNotifier.new,
);
