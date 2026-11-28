import 'package:db_client/state/key_bindings.dart';
import 'package:db_client/state/providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('encode and decode round-trip', () {
    const b = KeyBinding(LogicalKeyboardKey.keyR, primary: true, alt: true);
    expect(KeyBinding.decode(b.encode()), b);
    expect(KeyBinding.decode('nonsense'), isNull);
  });

  test('primary binds both Ctrl and Cmd', () {
    const b = KeyBinding(LogicalKeyboardKey.keyS, primary: true);
    expect(b.activators, hasLength(2));
    expect(b.isUsable, isTrue);
    expect(const KeyBinding(LogicalKeyboardKey.keyS).isUsable, isFalse);
    expect(const KeyBinding(LogicalKeyboardKey.f5).isUsable, isTrue);
  });

  test('custom bindings are saved, detect conflicts and reset', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    ProviderContainer make() => ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );

    final container = make();
    const f5 = KeyBinding(LogicalKeyboardKey.f5);
    container.read(keyBindingsProvider.notifier).set(AppShortcut.runScript, f5);
    expect(container.read(keyBindingsProvider)[AppShortcut.runScript], f5);
    expect(
      container
          .read(keyBindingsProvider)
          .conflict(AppShortcut.save.defaultBinding),
      AppShortcut.save,
    );

    // A new container reads the saved binding back.
    final reloaded = make();
    expect(reloaded.read(keyBindingsProvider)[AppShortcut.runScript], f5);

    reloaded.read(keyBindingsProvider.notifier).resetAll();
    expect(
      reloaded.read(keyBindingsProvider)[AppShortcut.runScript],
      AppShortcut.runScript.defaultBinding,
    );
    container.dispose();
    reloaded.dispose();
  });
}
