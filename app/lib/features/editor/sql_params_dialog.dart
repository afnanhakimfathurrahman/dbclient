/// Asks for the values of a query's `:name` / `?` parameters before it
/// runs, as DBeaver does.
library;

import 'package:flutter/material.dart';

import '../../app/theme.dart';

/// What to do with the parameters: [values] to bind, or null to run the
/// SQL as written (for a `?` that is an operator, not a placeholder).
typedef SqlParamsChoice = ({Map<String, String>? values});

/// Shows a field per name in [names], prefilled from [remembered], which
/// receives the entered values. Null if cancelled.
Future<SqlParamsChoice?> showSqlParamsDialog(
  BuildContext context, {
  required List<String> names,
  required Map<String, String> remembered,
}) => showDialog<SqlParamsChoice>(
  context: context,
  builder: (_) => _SqlParamsDialog(names: names, remembered: remembered),
);

class _SqlParamsDialog extends StatefulWidget {
  const _SqlParamsDialog({required this.names, required this.remembered});

  final List<String> names;
  final Map<String, String> remembered;

  @override
  State<_SqlParamsDialog> createState() => _SqlParamsDialogState();
}

class _SqlParamsDialogState extends State<_SqlParamsDialog> {
  late final _fields = {
    for (final name in widget.names)
      name: TextEditingController(text: widget.remembered[name] ?? ''),
  };

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  void _run() {
    final values = {
      for (final MapEntry(:key, :value) in _fields.entries) key: value.text,
    };
    widget.remembered.addAll(values);
    Navigator.pop<SqlParamsChoice>(context, (values: values));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Query parameters'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                "Values are inserted as SQL: quote text ('abc'); numbers, "
                'NULL and expressions as is. Empty means NULL.',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              for (final (i, name) in widget.names.indexed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextField(
                    controller: _fields[name],
                    autofocus: i == 0,
                    style: monoStyle,
                    decoration: InputDecoration(
                      labelText: int.tryParse(name) == null
                          ? ':$name'
                          : '? #$name',
                      hintText: 'NULL',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    textInputAction: i == widget.names.length - 1
                        ? TextInputAction.done
                        : TextInputAction.next,
                    onSubmitted: i == widget.names.length - 1
                        ? (_) => _run()
                        : null,
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.pop<SqlParamsChoice>(context, (values: null)),
          child: const Text('Run as is'),
        ),
        FilledButton(onPressed: _run, child: const Text('Run')),
      ],
    );
  }
}
