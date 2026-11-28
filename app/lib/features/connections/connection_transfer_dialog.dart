/// Import and export of saved connections (see `connection_transfer.dart`).
library;

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart' as share;

import '../../app/theme.dart';
import '../../data/connection_transfer.dart';
import '../../drivers/driver.dart';
import '../../state/providers.dart';

void _snack(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

/// Lets the user pick connection files (this app's export, DBeaver's
/// `data-sources.json` and `credentials-config.json`, a Compass export, or
/// a list of URIs), then choose which connections to add.
Future<void> importConnections(BuildContext context, WidgetRef ref) async {
  final picked = await openFiles(
    acceptedTypeGroups: const [
      XTypeGroup(label: 'Connections', extensions: ['json', 'txt']),
      XTypeGroup(label: 'All files'),
    ],
  );
  if (picked.isEmpty) return;
  final files = <ImportFile>[];
  for (final f in picked) {
    try {
      files.add(ImportFile(f.name, await f.readAsBytes()));
    } on Exception catch (e) {
      if (context.mounted) _snack(context, 'Could not read ${f.name}: $e');
      return;
    }
  }
  final result = parseConnectionFiles(files);
  if (!context.mounted) return;
  if (result.connections.isEmpty) {
    _snack(
      context,
      result.warnings.isEmpty
          ? 'No connections found'
          : 'No connections found: ${result.warnings.join('; ')}',
    );
    return;
  }
  final existing = ref.read(connectionsProvider).value ?? const [];
  final chosen = await showDialog<List<ImportedConnection>>(
    context: context,
    builder: (_) => _ImportDialog(result: result, existing: existing),
  );
  if (chosen == null || chosen.isEmpty) return;
  final repo = ref.read(connectionRepositoryProvider);
  for (final c in chosen) {
    await repo.save(c.config, password: c.password);
  }
  if (context.mounted) {
    _snack(
      context,
      'Imported ${chosen.length} connection${chosen.length == 1 ? '' : 's'}',
    );
  }
}

/// Lets the user choose a format and connections, then saves them to a
/// file (desktop) or shares it (mobile).
Future<void> exportConnections(BuildContext context, WidgetRef ref) async {
  final all = ref.read(connectionsProvider).value ?? const [];
  if (all.isEmpty) {
    _snack(context, 'No connections to export');
    return;
  }
  final request = await showDialog<_ExportRequest>(
    context: context,
    builder: (_) => _ExportDialog(connections: all),
  );
  if (request == null || !context.mounted) return;
  final repo = ref.read(connectionRepositoryProvider);
  final withPasswords = <(ConnectionConfig, String?)>[
    for (final c in request.connections)
      (c, request.passwords ? await repo.readPassword(c.id) : null),
  ];
  final text = switch (request.format) {
    ConnectionExportFormat.native => exportNative(withPasswords),
    ConnectionExportFormat.dbeaver => exportDbeaver(request.connections),
    ConnectionExportFormat.compass => exportCompass(withPasswords),
  };
  if (!context.mounted) return;
  final message = await _saveText(context, request.format.fileName, text);
  if (message != null && context.mounted) _snack(context, message);
}

Future<String?> _saveText(
  BuildContext context,
  String name,
  String text,
) async {
  if (Platform.isAndroid || Platform.isIOS) {
    final box = context.findRenderObject() as RenderBox?;
    final dir = await Directory.systemTemp.createTemp('connections');
    try {
      final file = File(p.join(dir.path, name));
      await file.writeAsString(text);
      final result = await share.SharePlus.instance.share(
        share.ShareParams(
          files: [share.XFile(file.path, mimeType: 'application/json')],
          // Required on iPad to anchor the share popover.
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
      return result.status == share.ShareResultStatus.dismissed
          ? null
          : 'Shared $name';
    } finally {
      await dir.delete(recursive: true);
    }
  }
  final location = await getSaveLocation(
    suggestedName: name,
    acceptedTypeGroups: const [
      XTypeGroup(label: 'JSON', extensions: ['json']),
    ],
  );
  if (location == null) return null;
  var path = location.path;
  if (p.extension(path).isEmpty) path = '$path.json';
  try {
    await File(path).writeAsString(text);
  } on FileSystemException catch (e) {
    return 'Could not save: ${e.message}';
  }
  return 'Saved to $path';
}

bool _sameTarget(ConnectionConfig a, ConnectionConfig b) =>
    a.engine == b.engine &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    a.port == b.port &&
    a.database == b.database &&
    a.username == b.username;

class _ImportDialog extends StatefulWidget {
  const _ImportDialog({required this.result, required this.existing});

  final ConnectionImport result;
  final List<ConnectionConfig> existing;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  late final _duplicate = [
    for (final c in widget.result.connections)
      widget.existing.any((e) => _sameTarget(e, c.config)),
  ];

  // Connections already saved start unchecked.
  late final _selected = [for (final d in _duplicate) !d];

  // The tag (color) each connection is imported with.
  late final _colors = [
    for (final c in widget.result.connections) c.config.color,
  ];

  void _tagSelected(int color) => setState(() {
    for (var i = 0; i < _colors.length; i++) {
      if (_selected[i]) _colors[i] = color;
    }
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final items = widget.result.connections;
    final count = _selected.where((s) => s).length;
    return AlertDialog(
      title: const Text('Import Connections'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '$count of ${items.length} selected',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                _TagMenu(
                  enabled: count > 0,
                  onSelected: _tagSelected,
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.sell_outlined, size: 14),
                      SizedBox(width: 4),
                      Text('Tag selected', style: TextStyle(fontSize: 12)),
                      Icon(Icons.arrow_drop_down, size: 18),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: items.length,
                itemBuilder: (_, i) {
                  final c = items[i].config;
                  return CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _selected[i],
                    onChanged: (v) => setState(() => _selected[i] = v!),
                    secondary: _TagMenu(
                      onSelected: (color) => setState(() => _colors[i] = color),
                      child: _TagChip(_colors[i]),
                    ),
                    title: Text(c.name, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      [
                        c.engine.label,
                        c.displayAddress,
                        if (items[i].password != null) 'with password',
                        if (_duplicate[i]) 'already saved',
                      ].join(' · '),
                      overflow: TextOverflow.ellipsis,
                    ),
                  );
                },
              ),
            ),
            if (widget.result.warnings.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final w in widget.result.warnings)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 14,
                        color: scheme.tertiary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          w,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: count == 0
              ? null
              : () => Navigator.of(context).pop([
                  for (var i = 0; i < items.length; i++)
                    if (_selected[i])
                      ImportedConnection(
                        items[i].config.copyWith(color: _colors[i]),
                        password: items[i].password,
                      ),
                ]),
          child: Text('Import $count'),
        ),
      ],
    );
  }
}

/// Opens a menu of the environment tags; [onSelected] gets the tag's color.
class _TagMenu extends StatelessWidget {
  const _TagMenu({
    required this.onSelected,
    required this.child,
    this.enabled = true,
  });

  final ValueChanged<int> onSelected;
  final Widget child;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<int>(
      enabled: enabled,
      tooltip: 'Tag',
      onSelected: onSelected,
      itemBuilder: (_) => [
        for (final color in connectionColors)
          PopupMenuItem(value: color, height: 36, child: _TagChip(color)),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: child,
      ),
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip(this.color);

  final int color;

  @override
  Widget build(BuildContext context) {
    final c = Color(color);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.circle, size: 10, color: c),
        const SizedBox(width: 6),
        Text(
          connectionColorLabels[color] ?? 'Custom',
          style: TextStyle(fontSize: 12, color: c, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

class _ExportRequest {
  const _ExportRequest(this.format, this.connections, this.passwords);

  final ConnectionExportFormat format;
  final List<ConnectionConfig> connections;
  final bool passwords;
}

class _ExportDialog extends StatefulWidget {
  const _ExportDialog({required this.connections});

  final List<ConnectionConfig> connections;

  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  var _format = ConnectionExportFormat.native;
  var _passwords = false;
  final _excluded = <String>{};

  List<ConnectionConfig> get _supported => [
    for (final c in widget.connections)
      if (_format.supports(c.engine)) c,
  ];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final supported = _supported;
    final chosen = [
      for (final c in supported)
        if (!_excluded.contains(c.id)) c,
    ];
    final skipped = widget.connections.length - supported.length;
    return AlertDialog(
      title: const Text('Export Connections'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<ConnectionExportFormat>(
              showSelectedIcon: false,
              segments: [
                for (final f in ConnectionExportFormat.values)
                  ButtonSegment(value: f, label: Text(f.label)),
              ],
              selected: {_format},
              onSelectionChanged: (s) => setState(() => _format = s.first),
            ),
            const SizedBox(height: 6),
            Text(switch (_format) {
              ConnectionExportFormat.native =>
                'For importing into DB Client on another device.',
              ConnectionExportFormat.dbeaver =>
                'Copy into DBeaver\'s workspace as '
                    '.dbeaver/data-sources.json. Passwords are not included.',
              ConnectionExportFormat.compass =>
                'Import in Compass with "Import connections". '
                    'MongoDB connections only.',
            }, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
            if (skipped > 0)
              Text(
                '$skipped connection${skipped == 1 ? '' : 's'} not supported '
                'by ${_format.label} left out.',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final c in supported)
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: !_excluded.contains(c.id),
                      onChanged: (v) => setState(
                        () => v! ? _excluded.remove(c.id) : _excluded.add(c.id),
                      ),
                      title: Text(c.name, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        '${c.engine.label} · ${c.displayAddress}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
            if (_format.supportsPasswords)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _passwords,
                onChanged: (v) => setState(() => _passwords = v!),
                title: const Text('Include saved passwords'),
                subtitle: _passwords
                    ? Text(
                        'Passwords are written in plain text. Keep the file '
                        'private.',
                        style: TextStyle(color: scheme.error),
                      )
                    : null,
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: chosen.isEmpty
              ? null
              : () => Navigator.of(context).pop(
                  _ExportRequest(
                    _format,
                    chosen,
                    _passwords && _format.supportsPasswords,
                  ),
                ),
          child: Text('Export ${chosen.length}'),
        ),
      ],
    );
  }
}
