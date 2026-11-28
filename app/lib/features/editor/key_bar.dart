/// A row of keys above the phone keyboard for the query editors: Run,
/// cursor moves, symbols and keywords that are awkward to type on a phone.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:re_editor/re_editor.dart';

import '../../app/theme.dart';

/// Whether the key bar is used on this device.
bool get keyBarSupported => Platform.isAndroid || Platform.isIOS;

const sqlKeyBarTokens = [
  '*', '=', "'", '(', ',', ';', '.', '<', '>', //
  'SELECT ', 'FROM ', 'WHERE ', 'AND ', 'JOIN ', 'ON ', 'ORDER BY ', //
  'GROUP BY ', 'LIMIT ', 'COUNT(*)', 'NULL',
];

const mongoKeyBarTokens = [
  '.', '(', '{', '[', ':', '"', ',', r'$', //
  'db.', 'find(', 'aggregate([', 'countDocuments(', r'$match', r'$group', //
  'limit(', 'sort(',
];

/// Openers inserted with their closer, cursor between.
const _pairs = {'(': ')', '{': '}', '[': ']', "'": "'", '"': '"'};

class EditorKeyBar extends StatelessWidget {
  const EditorKeyBar({
    super.key,
    required this.controller,
    required this.tokens,
    required this.onRun,
  });

  final CodeLineEditingController controller;
  final List<String> tokens;
  final VoidCallback? onRun;

  void _insert(String token) {
    // Tokens like "find(" or "aggregate([" get their closers too.
    final closers = [for (final ch in token.split('').reversed) ?_pairs[ch]]
        .join();
    if (closers.isNotEmpty && controller.selection.isCollapsed) {
      controller.replaceSelection('$token$closers');
      for (var i = 0; i < closers.length; i++) {
        controller.moveCursor(AxisDirection.left);
      }
    } else {
      controller.replaceSelection(token);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget key(Widget child, VoidCallback? onTap, {String? tooltip}) {
      final button = InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 36),
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(6),
          ),
          child: child,
        ),
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: tooltip == null
            ? button
            : Tooltip(message: tooltip, child: button),
      );
    }

    Widget icon(IconData data) => Icon(data, size: 18);

    // Part of the editor's tap group, so tapping a key keeps the editor
    // focused and the keyboard open.
    return CodeEditorTapRegion(
      child: Container(
        height: 42,
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          border: Border(top: BorderSide(color: scheme.outlineVariant)),
        ),
        child: Row(
          children: [
            const SizedBox(width: 4),
            key(
              const Icon(
                Icons.play_arrow_rounded,
                size: 20,
                color: Color(0xFF10B981),
              ),
              onRun,
              tooltip: 'Run statement',
            ),
            Expanded(
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(vertical: 4),
                children: [
                  key(
                    icon(Icons.keyboard_tab_rounded),
                    controller.applyIndent,
                    tooltip: 'Indent',
                  ),
                  key(
                    icon(Icons.chevron_left_rounded),
                    () => controller.moveCursor(AxisDirection.left),
                  ),
                  key(
                    icon(Icons.chevron_right_rounded),
                    () => controller.moveCursor(AxisDirection.right),
                  ),
                  key(
                    icon(Icons.undo_rounded),
                    controller.undo,
                    tooltip: 'Undo',
                  ),
                  for (final t in tokens)
                    key(
                      Text(
                        t.trim(),
                        style: monoBadgeStyle.copyWith(
                          fontSize: 13,
                          color: scheme.onSurface,
                        ),
                      ),
                      () => _insert(t),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
