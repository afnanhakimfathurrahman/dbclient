import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:decimal/decimal.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';

import '../../drivers/document.dart';
import '../../drivers/export.dart';
import '../../drivers/mongodb/mongo_json.dart';
import '../../state/workspace_tabs.dart';
import '../results/export_dialog.dart';

enum _Scope { page, all }

/// Exports the collection's current page, or every document its last query
/// matches, as JSON (Relaxed Extended JSON) or CSV (top-level fields).
/// [driver] connects when exporting all documents.
Future<void> showExportDocumentsDialog(
  BuildContext context, {
  required CollectionTab tab,
  required Future<DocumentDriver?> Function() driver,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _ExportDocumentsDialog(tab: tab, driver: driver),
);

/// Writes [documents] to [sink] as they arrive, so only the document being
/// written is held in memory. Returns how many were written.
///
/// CSV columns are every top-level field seen; as later documents can add
/// fields, rows go to a temporary file first and the header is written
/// once all are known. [onProgress] gets the count every few hundred
/// documents; [cancelled] is checked as often.
Future<int> writeDocuments(
  Stream<Map<String, dynamic>> documents,
  ExportFormat format,
  IOSink sink, {
  void Function(int count)? onProgress,
  bool Function()? cancelled,
}) async {
  var count = 0;
  // Lets the UI repaint, the sink drain and the user cancel.
  Future<void> checkpoint(IOSink out) async {
    if (++count % 500 != 0) return;
    if (cancelled?.call() ?? false) throw const ExportCancelled();
    onProgress?.call(count);
    await out.flush();
  }

  if (format != ExportFormat.csv) {
    const encoder = JsonEncoder.withIndent('  ');
    sink.write('[');
    await for (final doc in documents) {
      sink
        ..write(count == 0 ? '\n  ' : ',\n  ')
        ..write(encoder.convert(toExtendedJson(doc)).replaceAll('\n', '\n  '));
      await checkpoint(sink);
    }
    sink.write(count == 0 ? ']' : '\n]');
    onProgress?.call(count);
    return count;
  }

  // CSV: each row as a one-line JSON array of cells in the temporary
  // file (JSON escapes newlines), padded to the final column count after.
  final columns = <String, int>{};
  final dir = await Directory.systemTemp.createTemp('export');
  try {
    final rows = File('${dir.path}${Platform.pathSeparator}rows.jsonl');
    final out = rows.openWrite();
    try {
      await for (final doc in documents) {
        for (final key in doc.keys) {
          columns.putIfAbsent(key, () => columns.length);
        }
        final cells = List<String>.filled(columns.length, '');
        for (final MapEntry(:key, :value) in doc.entries) {
          cells[columns[key]!] = _csvText(value);
        }
        out.writeln(jsonEncode(cells));
        await checkpoint(out);
      }
    } finally {
      await out.close();
    }
    onProgress?.call(count);

    sink.write(columns.keys.map(ResultExporter.escapeCsv).join(','));
    var written = 0;
    await for (final line
        in rows
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final cells = (jsonDecode(line) as List).cast<String>();
      sink
        ..write('\n')
        ..write(cells.map(ResultExporter.escapeCsv).join(','))
        ..write(',' * (columns.length - cells.length));
      if (++written % 500 == 0) {
        if (cancelled?.call() ?? false) throw const ExportCancelled();
        await sink.flush();
      }
    }
    return count;
  } finally {
    await dir.delete(recursive: true);
  }
}

/// A field as CSV text: strings, numbers and booleans as they are, other
/// values in one-line mongosh syntax (like the Table view). Longs and
/// decimals stay plain numbers for spreadsheets.
String _csvText(Object? value) => switch (value) {
  null => '',
  String() => value,
  num() || bool() || Int64() || Decimal() => '$value',
  _ => formatMongoInline(value),
};

class _ExportDocumentsDialog extends StatefulWidget {
  const _ExportDocumentsDialog({required this.tab, required this.driver});

  final CollectionTab tab;
  final Future<DocumentDriver?> Function() driver;

  @override
  State<_ExportDocumentsDialog> createState() => _ExportDocumentsDialogState();
}

class _ExportDocumentsDialogState extends State<_ExportDocumentsDialog> {
  _Scope _scope = _Scope.page;
  ExportFormat _format = ExportFormat.json;
  bool _exporting = false;
  bool _cancelled = false;
  int _written = 0;

  CollectionTab get tab => widget.tab;

  Future<Stream<Map<String, dynamic>>> _documents() async {
    if (_scope == _Scope.page) {
      return Stream.fromIterable(tab.page?.documents ?? const []);
    }
    final driver = await widget.driver();
    if (driver == null) throw StateError('Not connected');
    return tab.streamAll(driver) ?? (throw StateError('Run the query first'));
  }

  Future<void> _export({bool share = false}) async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    setState(() {
      _exporting = true;
      _cancelled = false;
      _written = 0;
    });
    try {
      final message = await saveExport(
        context,
        write: (sink) async => writeDocuments(
          await _documents(),
          _format,
          sink,
          onProgress: (n) {
            if (mounted) setState(() => _written = n);
          },
          cancelled: () => _cancelled,
        ),
        format: _format,
        fileName: _scope == _Scope.page
            ? '${tab.collection}_${tab.skip + 1}-'
                  '${tab.skip + (tab.page?.documents.length ?? 0)}'
            : tab.collection,
        toShareSheet: share,
      );
      if (message == null) {
        if (mounted) setState(() => _exporting = false);
        return;
      }
      navigator.pop();
      messenger.showSnackBar(SnackBar(content: Text(message)));
    } on ExportCancelled {
      navigator.pop();
      messenger.showSnackBar(const SnackBar(content: Text('Export cancelled')));
    } catch (e) {
      if (mounted) setState(() => _exporting = false);
      messenger.showSnackBar(SnackBar(content: Text('Export failed: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shown = tab.page?.documents.length ?? 0;
    final total = tab.total;
    Widget label(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
    return AlertDialog(
      title: const Text('Export Documents'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            label('Documents'),
            RadioGroup<_Scope>(
              groupValue: _scope,
              onChanged: (v) {
                if (!_exporting && v != null) setState(() => _scope = v);
              },
              child: Column(
                children: [
                  RadioListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: _Scope.page,
                    title: const Text('Current page'),
                    subtitle: Text('$shown document${shown == 1 ? '' : 's'}'),
                  ),
                  RadioListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: _Scope.all,
                    title: const Text('All matching documents'),
                    subtitle: Text(
                      total != null
                          ? '$total document${total == 1 ? '' : 's'}'
                          : 'Runs the query again without paging',
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            label('Format'),
            SegmentedButton<ExportFormat>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: ExportFormat.json,
                  icon: Icon(Icons.data_object_rounded, size: 16),
                  label: Text('JSON'),
                ),
                ButtonSegment(
                  value: ExportFormat.csv,
                  icon: Icon(Icons.table_chart_outlined, size: 16),
                  label: Text('CSV'),
                ),
              ],
              selected: {_format},
              onSelectionChanged: _exporting
                  ? null
                  : (s) => setState(() => _format = s.first),
            ),
            const SizedBox(height: 8),
            Text(
              _exporting
                  ? 'Exported $_written'
                        '${total != null && _scope == _Scope.all ? ' of $total' : ''}'
                        ' documents…'
                  : _format == ExportFormat.json
                  ? 'Extended JSON, as mongoexport writes it.'
                  : 'One column per top-level field; nested values as text.',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _exporting
              ? (_cancelled ? null : () => setState(() => _cancelled = true))
              : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (Platform.isAndroid || Platform.isIOS)
          OutlinedButton.icon(
            icon: const Icon(Icons.share_rounded, size: 18),
            label: const Text('Share'),
            onPressed: _exporting ? null : () => _export(share: true),
          ),
        FilledButton.icon(
          icon: _exporting
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.file_download_outlined, size: 18),
          label: const Text('Export'),
          onPressed: _exporting ? null : _export,
        ),
      ],
    );
  }
}
