import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../drivers/document.dart';
import '../../drivers/driver.dart';
import '../../drivers/mongodb/collection_admin.dart';
import '../../state/providers.dart';
import '../../state/workspace_tabs.dart';
import '../connections/connection_dialog.dart';
import '../editor/production_guard.dart';

/// Drops [names] from [database] after the user confirms (see
/// [showDropCollectionsDialog]), then refreshes the navigator and closes
/// the dropped collections' tabs. True if something was dropped.
Future<bool> dropCollectionsWithConfirm(
  BuildContext context,
  WidgetRef ref, {
  required ConnectionConfig config,
  required String database,
  required List<String> names,
}) async {
  if (names.isEmpty) return false;
  final driver = config.readOnly
      ? null
      : await connectWithPrompt(context, ref, config);
  if (!config.readOnly && driver is! DocumentDriver) return false;
  if (!context.mounted) return false;
  final dropped = <String>[];
  await showDropCollectionsDialog(
    context,
    config: config,
    database: database,
    names: names,
    onDrop: () => dropCollections(
      driver! as DocumentDriver,
      database,
      names,
      onDropped: dropped.add,
    ),
  );
  if (dropped.isEmpty) return false;
  invalidateMetadata(ref, config.id);
  ref
      .read(workspaceTabsProvider.notifier)
      .collectionsDropped(config.id, database, dropped);
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          dropped.length == 1
              ? 'Collection "${dropped.single}" dropped'
              : '${dropped.length} collections dropped',
        ),
      ),
    );
  }
  return true;
}

/// Asks to drop [names] from [database], as Compass does: Drop stays
/// disabled until the user types the collection's name (or, for several,
/// the database's name). [onDrop] runs in the dialog and returns the
/// collections that failed. Resolves to true once something was dropped.
Future<bool?> showDropCollectionsDialog(
  BuildContext context, {
  required ConnectionConfig config,
  required String database,
  required List<String> names,
  required Future<Map<String, DriverException>> Function() onDrop,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _DropCollectionsDialog(
    config: config,
    database: database,
    names: names,
    onDrop: onDrop,
  ),
);

class _DropCollectionsDialog extends StatefulWidget {
  const _DropCollectionsDialog({
    required this.config,
    required this.database,
    required this.names,
    required this.onDrop,
  });

  final ConnectionConfig config;
  final String database;
  final List<String> names;
  final Future<Map<String, DriverException>> Function() onDrop;

  @override
  State<_DropCollectionsDialog> createState() => _DropCollectionsDialogState();
}

class _DropCollectionsDialogState extends State<_DropCollectionsDialog> {
  final _confirm = TextEditingController();
  bool _busy = false;

  /// After a run with failures: the errors per collection.
  Map<String, DriverException>? _failed;
  Object? _error;

  bool get _single => widget.names.length == 1;

  /// What the user types to confirm.
  String get _expected => _single ? widget.names.single : widget.database;

  @override
  void dispose() {
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _drop() async {
    if (_confirm.text != _expected || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final failed = await widget.onDrop();
      if (!mounted) return;
      if (failed.isEmpty) {
        Navigator.of(context).pop(true);
        return;
      }
      setState(() {
        _busy = false;
        _failed = failed;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e is DriverException ? e.message : '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final failed = _failed;
    final readOnly = widget.config.readOnly;
    final count = widget.names.length;
    return AlertDialog(
      icon: Icon(Icons.delete_forever_rounded, color: scheme.error),
      title: Text(_single ? 'Drop Collection' : 'Drop $count Collections'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (failed != null) ...[
              Text(
                failed.length == count
                    ? 'Nothing was dropped:'
                    : '${count - failed.length} dropped; these failed:',
              ),
              const SizedBox(height: 10),
              _NameList(
                lines: [
                  for (final e in failed.entries)
                    '${e.key}: ${e.value.message}',
                ],
                color: scheme.error,
              ),
            ] else ...[
              if (readOnly)
                Text(
                  '${widget.config.name} is read-only, so collections can\'t '
                  'be dropped.',
                )
              else ...[
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: _single
                            ? 'This permanently deletes the collection, its '
                                  'documents and indexes from '
                            : 'This permanently deletes these collections, '
                                  'their documents and indexes from ',
                      ),
                      TextSpan(
                        text: widget.database,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      TextSpan(
                        text: isProduction(widget.config)
                            ? ' on ${widget.config.name}, tagged Production.'
                            : '.',
                        style: isProduction(widget.config)
                            ? TextStyle(
                                color: scheme.error,
                                fontWeight: FontWeight.w600,
                              )
                            : null,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                _NameList(lines: widget.names, color: scheme.onSurface),
                const SizedBox(height: 14),
                Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: 'Type '),
                      TextSpan(
                        text: _expected,
                        style: monoBadgeStyle.copyWith(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      TextSpan(
                        text: _single
                            ? ' to confirm.'
                            : ' (the database name) to confirm.',
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _confirm,
                  autofocus: true,
                  enabled: !_busy,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: monoStyle.copyWith(fontSize: 13),
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    hintText: _expected,
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _drop(),
                ),
              ],
              if (_error case final error?) ...[
                const SizedBox(height: 10),
                Text(error, style: TextStyle(color: scheme.error)),
              ],
            ],
          ],
        ),
      ),
      actions: [
        if (failed != null || readOnly)
          FilledButton(
            autofocus: true,
            onPressed: () =>
                Navigator.of(context)
                    .pop(failed != null && failed.length < count),
            child: const Text('Close'),
          )
        else ...[
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            icon: _busy
                ? SizedBox.square(
                    dimension: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: scheme.onError,
                    ),
                  )
                : const Icon(Icons.delete_outline_rounded, size: 18),
            label: Text(_single ? 'Drop' : 'Drop $count'),
            onPressed: _confirm.text == _expected && !_busy ? _drop : null,
          ),
        ],
      ],
    );
  }
}

/// Collection names (or errors) in a scrolling box.
class _NameList extends StatelessWidget {
  const _NameList({required this.lines, required this.color});

  final List<String> lines;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 160),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: SingleChildScrollView(
        child: Text(
          lines.join('\n'),
          style: monoBadgeStyle.copyWith(fontSize: 12, color: color),
        ),
      ),
    );
  }
}
