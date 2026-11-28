/// Keyboard shortcut settings: lists every shortcut and lets the user
/// change the ones in [AppShortcut].
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../state/key_bindings.dart';

Future<void> showShortcutsDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const _ShortcutsDialog(),
);

class _ShortcutsDialog extends ConsumerWidget {
  const _ShortcutsDialog();

  Future<void> _change(
    BuildContext context,
    WidgetRef ref,
    AppShortcut shortcut,
  ) async {
    final binding = await showDialog<KeyBinding>(
      context: context,
      builder: (_) => _RecordDialog(shortcut: shortcut),
    );
    if (binding == null || !context.mounted) return;
    final bindings = ref.read(keyBindingsProvider);
    final taken = bindings.conflict(binding, except: shortcut);
    if (taken != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${binding.label} is used by ${taken.label}')),
      );
      return;
    }
    ref.read(keyBindingsProvider.notifier).set(shortcut, binding);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final bindings = ref.watch(keyBindingsProvider);
    final notifier = ref.read(keyBindingsProvider.notifier);
    final anyCustom = AppShortcut.values.any(bindings.isCustom);
    final heading = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.6,
      color: scheme.onSurfaceVariant,
    );

    return AlertDialog(
      title: const Text('Keyboard Shortcuts'),
      content: SizedBox(
        width: 440,
        child: ListView(
          shrinkWrap: true,
          children: [
            Text('CUSTOMIZABLE', style: heading),
            const SizedBox(height: 4),
            for (final s in AppShortcut.values)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(s.label),
                subtitle: bindings.isCustom(s)
                    ? Text('Default: ${s.defaultBinding.label}')
                    : null,
                onTap: () => _change(context, ref, s),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    KeyCap(bindings.label(s)),
                    IconButton(
                      tooltip: 'Change',
                      icon: const Icon(Icons.edit_outlined, size: 16),
                      onPressed: () => _change(context, ref, s),
                    ),
                    IconButton(
                      tooltip: 'Reset to default',
                      icon: const Icon(Icons.restart_alt_rounded, size: 16),
                      onPressed: bindings.isCustom(s)
                          ? () => notifier.reset(s)
                          : null,
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            Text('BUILT IN', style: heading),
            const SizedBox(height: 4),
            for (final (label, keys) in fixedShortcuts)
              ListTile(
                dense: true,
                contentPadding: const EdgeInsets.only(right: 80),
                title: Text(label),
                trailing: KeyCap(keys),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: anyCustom ? notifier.resetAll : null,
          child: const Text('Reset all'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

/// Waits for a key press and returns it as a [KeyBinding].
class _RecordDialog extends StatefulWidget {
  const _RecordDialog({required this.shortcut});

  final AppShortcut shortcut;

  @override
  State<_RecordDialog> createState() => _RecordDialogState();
}

class _RecordDialogState extends State<_RecordDialog> {
  String? _error;

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    final binding = KeyBinding.fromEvent(event);
    if (binding == null) return KeyEventResult.handled;
    if (!binding.isUsable) {
      setState(() => _error = 'Add Ctrl, Cmd or Alt, or use a function key.');
      return KeyEventResult.handled;
    }
    Navigator.of(context).pop(binding);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Focus(
      autofocus: true,
      onKeyEvent: _onKey,
      child: AlertDialog(
        title: Text(widget.shortcut.label),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.keyboard_rounded, size: 32, color: scheme.primary),
            const SizedBox(height: 10),
            const Text('Press the new key combination.'),
            const SizedBox(height: 4),
            Text(
              _error ?? 'Esc cancels.',
              style: TextStyle(
                fontSize: 12,
                color: _error != null ? scheme.error : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }
}

/// A key combination drawn as a keyboard key.
class KeyCap extends StatelessWidget {
  const KeyCap(this.keys, {super.key});

  final String keys;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Text(
        keys,
        style: monoBadgeStyle.copyWith(fontSize: 10, color: scheme.onSurface),
      ),
    );
  }
}
