/// Checks before running queries: read-only connections only read, and
/// destructive statements on Production-tagged connections need a confirm.
library;

import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../drivers/driver.dart';
import '../../drivers/query_guard.dart';

bool isProduction(ConnectionConfig config) =>
    connectionColorLabels[config.color] == 'Production';

/// Throws if [config] is read-only and any of [statements] writes; for
/// actions that already show their SQL (data edits, DDL dialogs).
void checkReadOnlySql(ConnectionConfig config, List<String> statements) {
  if (!config.readOnly) return;
  if (statements.any((s) => classifySql(s) != StatementKind.read)) {
    throw readOnlyError('changing data or schema');
  }
}

/// True if [statements] may run on [config]: on a read-only connection
/// writes are refused, and on a Production one destructive statements
/// need the user's confirmation.
Future<bool> confirmSqlRun(
  BuildContext context,
  ConnectionConfig config,
  List<String> statements,
) async {
  final kinds = [for (final s in statements) classifySql(s)];
  if (config.readOnly) {
    final blocked = [
      for (final (i, s) in statements.indexed)
        if (kinds[i] != StatementKind.read) s,
    ];
    if (blocked.isEmpty) return true;
    await showDialog<void>(
      context: context,
      builder: (_) => _GuardDialog(
        config: config,
        title: 'Read-only connection',
        message:
            '${config.name} is read-only, so these statements were not run:',
        statements: blocked,
      ),
    );
    return false;
  }
  if (!isProduction(config)) return true;
  final risky = [
    for (final (i, s) in statements.indexed)
      if (kinds[i] == StatementKind.destructive) s,
  ];
  if (risky.isEmpty) return true;
  return await _confirm(context, config, risky);
}

/// Like [confirmSqlRun] for a MongoDB shell script; read-only is enforced
/// by the driver.
Future<bool> confirmMongoRun(
  BuildContext context,
  ConnectionConfig config,
  String script,
) async {
  if (config.readOnly || !isProduction(config)) return true;
  if (!isMongoScriptDestructive(script)) return true;
  return _confirm(context, config, [script]);
}

Future<bool> _confirm(
  BuildContext context,
  ConnectionConfig config,
  List<String> statements,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (_) => _GuardDialog(
        config: config,
        title: 'Run on Production?',
        message:
            'This drops or deletes data on ${config.name}, which is '
            'tagged Production:',
        statements: statements,
        confirmLabel: 'Run anyway',
      ),
    ) ??
    false;

class _GuardDialog extends StatelessWidget {
  const _GuardDialog({
    required this.config,
    required this.title,
    required this.message,
    required this.statements,
    this.confirmLabel,
  });

  final ConnectionConfig config;
  final String title;
  final String message;
  final List<String> statements;

  /// Null for a notice with only a Close button.
  final String? confirmLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const shown = 5;
    return AlertDialog(
      icon: Icon(
        confirmLabel == null
            ? Icons.lock_outline_rounded
            : Icons.warning_rounded,
        color: confirmLabel == null ? scheme.primary : scheme.error,
      ),
      title: Text(title),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(message),
            const SizedBox(height: 10),
            Flexible(
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: SingleChildScrollView(
                  child: Text(
                    [
                      for (final s in statements.take(shown))
                        s.trim().length > 300
                            ? '${s.trim().substring(0, 300)}…'
                            : s.trim(),
                      if (statements.length > shown)
                        '… and ${statements.length - shown} more',
                    ].join('\n\n'),
                    style: monoBadgeStyle.copyWith(
                      fontSize: 12,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (confirmLabel == null)
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          )
        else ...[
          // Cancel has focus, so Enter doesn't run it by accident.
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: scheme.error),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(confirmLabel!),
          ),
        ],
      ],
    );
  }
}

/// A small badge for the editor toolbar: PRODUCTION or READ-ONLY.
class ConnectionGuardBadge extends StatelessWidget {
  const ConnectionGuardBadge({super.key, required this.config});

  final ConnectionConfig? config;

  @override
  Widget build(BuildContext context) {
    final config = this.config;
    if (config == null) return const SizedBox.shrink();
    final readOnly = config.readOnly;
    if (!readOnly && !isProduction(config)) return const SizedBox.shrink();
    final color = readOnly
        ? Theme.of(context).colorScheme.primary
        : Color(config.color);
    return Tooltip(
      message: readOnly
          ? 'Read-only: only reads run on this connection'
          : 'Production: destructive statements ask first',
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 6),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: color.withValues(alpha: 0.5)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              readOnly ? Icons.lock_outline_rounded : Icons.shield_outlined,
              size: 11,
              color: color,
            ),
            // Icon only on phones, where the toolbar is tight.
            if (MediaQuery.sizeOf(context).width >= 600) ...[
              const SizedBox(width: 3),
              Text(
                readOnly ? 'READ-ONLY' : 'PRODUCTION',
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.4,
                  color: color,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
