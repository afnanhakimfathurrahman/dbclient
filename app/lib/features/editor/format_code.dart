/// The query editors' Format action (Shift+Alt+F).
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:re_editor/re_editor.dart';

class _FormatIntent extends Intent {
  const _FormatIntent();
}

/// Formats the selection, or the whole text when nothing is selected, as
/// one undoable edit. Whitespace around the formatted code is kept, so a
/// selection in the middle of a line stays in place.
void formatCode(
  CodeLineEditingController controller,
  String Function(String) format,
) {
  final before = controller.selection;
  final source = before.isCollapsed ? controller.text : controller.selectedText;
  final code = source.trim();
  if (code.isEmpty) return;
  final leading = source.substring(0, source.indexOf(code));
  final trailing = source.substring(leading.length + code.length);
  final formatted = '$leading${format(code).trim()}$trailing';
  if (formatted == source) return;
  if (before.isCollapsed) controller.selectAll();
  controller.replaceSelection(formatted);
}

/// Shift+Alt+F runs [onFormat] while focus is in [child].
class FormatShortcut extends StatelessWidget {
  const FormatShortcut({
    super.key,
    required this.onFormat,
    required this.child,
  });

  final VoidCallback onFormat;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Actions(
      actions: {
        _FormatIntent: CallbackAction<_FormatIntent>(
          onInvoke: (_) => onFormat(),
        ),
      },
      child: Shortcuts(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.keyF, shift: true, alt: true):
              _FormatIntent(),
        },
        child: child,
      ),
    );
  }
}

/// Toolbar button for the Format action.
class FormatButton extends StatelessWidget {
  const FormatButton({super.key, required this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final isMac = Theme.of(context).platform == TargetPlatform.macOS;
    return IconButton(
      tooltip: 'Format (${isMac ? '⇧⌥F' : 'Shift+Alt+F'})',
      icon: const Icon(Icons.format_align_left_rounded, size: 18),
      onPressed: onPressed,
    );
  }
}
