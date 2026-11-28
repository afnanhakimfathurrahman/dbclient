/// One result row as a list of column: value pairs, with previous and
/// next. Easier to read than a wide grid, especially on a phone.
library;

import 'package:flutter/material.dart';

import '../../app/theme.dart';

class RowDetail extends StatefulWidget {
  const RowDetail({
    super.key,
    required this.columns,
    required this.rowCount,
    required this.initialRow,
    required this.valueAt,
    required this.onCopy,
    this.onRowChanged,
  });

  /// (name, data type) of each column.
  final List<(String, String)> columns;
  final int rowCount;
  final int initialRow;

  /// Full text of a cell, or null for NULL.
  final String? Function(int row, int column) valueAt;
  final ValueChanged<String> onCopy;

  /// Called when the shown row changes, to follow it in the grid.
  final ValueChanged<int>? onRowChanged;

  @override
  State<RowDetail> createState() => _RowDetailState();
}

class _RowDetailState extends State<RowDetail> {
  late int _row = widget.initialRow;
  String _filter = '';

  /// Values longer than this many lines are cut until expanded.
  static const _maxLines = 6;
  final _expanded = <int>{};

  void _go(int delta) {
    final next = _row + delta;
    if (next < 0 || next >= widget.rowCount) return;
    setState(() {
      _row = next;
      _expanded.clear();
    });
    widget.onRowChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final columns = [
      for (final (i, (name, _)) in widget.columns.indexed)
        if (_filter.isEmpty || name.toLowerCase().contains(_filter)) i,
    ];
    final copyRow = [
      for (final (i, (name, _)) in widget.columns.indexed)
        '$name: ${widget.valueAt(_row, i) ?? 'NULL'}',
    ].join('\n');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Row ${_row + 1} of ${widget.rowCount}',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Copy row',
                icon: const Icon(Icons.copy_all_rounded, size: 18),
                onPressed: () => widget.onCopy(copyRow),
              ),
              IconButton(
                tooltip: 'Previous row',
                icon: const Icon(Icons.keyboard_arrow_up_rounded),
                onPressed: _row > 0 ? () => _go(-1) : null,
              ),
              IconButton(
                tooltip: 'Next row',
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
                onPressed: _row < widget.rowCount - 1 ? () => _go(1) : null,
              ),
            ],
          ),
        ),
        if (widget.columns.length > 8)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search, size: 16),
                hintText: 'Filter columns',
              ),
              onChanged: (v) =>
                  setState(() => _filter = v.trim().toLowerCase()),
            ),
          ),
        const Divider(height: 1),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(vertical: 4),
            itemCount: columns.length,
            separatorBuilder: (_, _) => Divider(
              height: 1,
              indent: 16,
              color: scheme.outlineVariant.withValues(alpha: 0.5),
            ),
            itemBuilder: (context, index) {
              final c = columns[index];
              final (name, type) = widget.columns[c];
              final value = widget.valueAt(_row, c);
              final expanded = _expanded.contains(c);
              return InkWell(
                onTap: value == null
                    ? null
                    : () => setState(
                        () => expanded ? _expanded.remove(c) : _expanded.add(c),
                      ),
                onLongPress: () => widget.onCopy(value ?? 'NULL'),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: name,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  TextSpan(
                                    text: '  $type',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                              style: const TextStyle(fontSize: 12),
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 3),
                            Text(
                              value ?? 'NULL',
                              maxLines: expanded ? null : _maxLines,
                              overflow: expanded ? null : TextOverflow.ellipsis,
                              style: monoStyle.copyWith(
                                fontSize: 12.5,
                                fontStyle: value == null
                                    ? FontStyle.italic
                                    : null,
                                color: value == null
                                    ? scheme.outline
                                    : scheme.onSurface,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Copy value',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.copy_rounded, size: 15),
                        onPressed: () => widget.onCopy(value ?? 'NULL'),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
