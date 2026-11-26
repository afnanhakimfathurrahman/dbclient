import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:re_editor/re_editor.dart';

/// Find (Ctrl/Cmd+F) and replace (Ctrl+H, Ctrl/Cmd+Alt+F) bar shown at the
/// top right of a code editor. Replace is hidden when [readOnly].
class CodeFindPanel extends StatelessWidget implements PreferredSizeWidget {
  const CodeFindPanel({
    super.key,
    required this.controller,
    required this.readOnly,
  });

  final CodeFindController controller;
  final bool readOnly;

  static const _rowHeight = 32.0;
  static const _width = 380.0;
  static const _margin = EdgeInsets.only(top: 4, right: 14, bottom: 4);

  bool get _replacing => !readOnly && (controller.value?.replaceMode ?? false);

  @override
  Size get preferredSize => Size(
    double.infinity,
    controller.value == null
        ? 0
        : (_replacing ? _rowHeight * 2 : _rowHeight) + _margin.vertical,
  );

  @override
  Widget build(BuildContext context) {
    final value = controller.value;
    if (value == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final result = value.result;
    final hasMatch = result != null && result.matches.isNotEmpty;
    final count = hasMatch
        ? '${result.index + 1} of ${result.matches.length}'
        : 'No results';

    return Container(
      margin: _margin,
      alignment: Alignment.topRight,
      child: Material(
        elevation: 3,
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          width: _width,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: _rowHeight,
                child: Row(
                  children: [
                    if (!readOnly)
                      _button(
                        icon: _replacing
                            ? Icons.expand_more_rounded
                            : Icons.chevron_right_rounded,
                        tooltip: 'Toggle replace',
                        onPressed: controller.toggleMode,
                      )
                    else
                      const SizedBox(width: 8),
                    Expanded(
                      child: _field(
                        context,
                        controller.findInputController,
                        controller.findInputFocusNode,
                        'Find',
                        onSubmitted: hasMatch ? controller.nextMatch : null,
                      ),
                    ),
                    _toggle(
                      context,
                      'Aa',
                      'Match case',
                      value.option.caseSensitive,
                      controller.toggleCaseSensitive,
                    ),
                    _toggle(
                      context,
                      '.*',
                      'Regular expression',
                      value.option.regex,
                      controller.toggleRegex,
                    ),
                    SizedBox(
                      width: 66,
                      child: Text(
                        count,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11,
                          color: hasMatch || value.option.pattern.isEmpty
                              ? scheme.onSurfaceVariant
                              : scheme.error,
                        ),
                      ),
                    ),
                    _button(
                      icon: Icons.arrow_upward_rounded,
                      tooltip: 'Previous match (Shift+Enter)',
                      onPressed: hasMatch ? controller.previousMatch : null,
                    ),
                    _button(
                      icon: Icons.arrow_downward_rounded,
                      tooltip: 'Next match (Enter)',
                      onPressed: hasMatch ? controller.nextMatch : null,
                    ),
                    _button(
                      icon: Icons.close_rounded,
                      tooltip: 'Close (Esc)',
                      onPressed: controller.close,
                    ),
                  ],
                ),
              ),
              if (_replacing)
                SizedBox(
                  height: _rowHeight,
                  child: Row(
                    children: [
                      const SizedBox(width: 28),
                      Expanded(
                        child: _field(
                          context,
                          controller.replaceInputController,
                          controller.replaceInputFocusNode,
                          'Replace',
                          onSubmitted: hasMatch
                              ? controller.replaceMatch
                              : null,
                        ),
                      ),
                      _button(
                        icon: Icons.find_replace_rounded,
                        tooltip: 'Replace',
                        onPressed: hasMatch ? controller.replaceMatch : null,
                      ),
                      _button(
                        icon: Icons.done_all_rounded,
                        tooltip: 'Replace all',
                        onPressed: hasMatch
                            ? controller.replaceAllMatches
                            : null,
                      ),
                      const SizedBox(width: 4),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _field(
    BuildContext context,
    TextEditingController text,
    FocusNode focus,
    String hint, {
    VoidCallback? onSubmitted,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: CallbackShortcuts(
        bindings: {
          // Enter goes to the next match; Shift+Enter to the previous.
          const SingleActivator(LogicalKeyboardKey.enter, shift: true): () {
            if (controller.value?.result?.matches.isNotEmpty ?? false) {
              controller.previousMatch();
            }
          },
        },
        child: TextField(
          controller: text,
          focusNode: focus,
          maxLines: 1,
          style: const TextStyle(fontSize: 12.5),
          onSubmitted: (_) {
            onSubmitted?.call();
            // Keep typing in the box after Enter.
            focus.requestFocus();
          },
          decoration: InputDecoration(
            isDense: true,
            hintText: hint,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 8,
              vertical: 7,
            ),
            border: const OutlineInputBorder(),
          ),
        ),
      ),
    );
  }

  Widget _toggle(
    BuildContext context,
    String label,
    String tooltip,
    bool on,
    VoidCallback onPressed,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          width: 26,
          height: 22,
          margin: const EdgeInsets.only(left: 3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: on ? scheme.primaryContainer : null,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: on ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  Widget _button({
    required IconData icon,
    required String tooltip,
    VoidCallback? onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      iconSize: 16,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(4),
      constraints: const BoxConstraints.tightFor(width: 26, height: 26),
      icon: Icon(icon),
      onPressed: onPressed,
    );
  }
}
