/// The app menu (File, Settings, Help): a menu bar on desktop and an
/// overflow menu on phones.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../state/key_bindings.dart';
import '../ai/ai_settings_dialog.dart';
import '../connections/connection_dialog.dart';
import '../editor/script_files.dart';
import 'shortcuts_dialog.dart';
import 'terms_dialog.dart';

/// The app's version, e.g. `0.0.8`; empty while loading or if unknown.
final appVersionProvider = FutureProvider<String>((ref) async {
  try {
    return (await PackageInfo.fromPlatform()).version;
  } on Exception {
    return '';
  }
});

Future<void> showAppAbout(BuildContext context, WidgetRef ref) async {
  final version = await ref.read(appVersionProvider.future);
  if (!context.mounted) return;
  final scheme = Theme.of(context).colorScheme;
  showAboutDialog(
    context: context,
    applicationName: 'DB Client',
    applicationVersion: version.isEmpty ? null : 'Version $version',
    applicationIcon: Icon(Icons.dns_rounded, size: 36, color: scheme.primary),
    children: const [
      SizedBox(height: 12),
      Text(
        'Cross-platform database IDE. Connects directly to PostgreSQL, '
        'MySQL, SQL Server, Oracle, ClickHouse, MongoDB and Redis, '
        'without intermediaries.',
      ),
    ],
  );
}

class AppAction {
  const AppAction(this.label, this.icon, this.onPressed, {this.shortcut});

  final String label;
  final IconData icon;
  final VoidCallback onPressed;
  final AppShortcut? shortcut;
}

/// The menus: (title, actions). Also searched by the command palette.
List<(String, List<AppAction>)> appMenus(BuildContext context, WidgetRef ref) =>
    [
      (
        'File',
        [
          AppAction(
            'New SQL Query',
            Icons.add_rounded,
            () => openNewSqlEditor(context, ref),
            shortcut: AppShortcut.newQuery,
          ),
          AppAction(
            'Open SQL File…',
            Icons.file_open_outlined,
            () => openSqlFile(context, ref),
            shortcut: AppShortcut.openFile,
          ),
          AppAction(
            'New Connection…',
            Icons.cable_rounded,
            () => showConnectionDialog(context),
          ),
        ],
      ),
      (
        'Settings',
        [
          AppAction(
            'Keyboard Shortcuts…',
            Icons.keyboard_rounded,
            () => showShortcutsDialog(context),
          ),
          AppAction(
            'AI Assistant…',
            Icons.auto_awesome_outlined,
            () => showAiSettingsDialog(context),
          ),
        ],
      ),
      (
        'Help',
        [
          AppAction(
            'Terms & Privacy',
            Icons.privacy_tip_outlined,
            () => showTermsDialog(context),
          ),
          AppAction(
            'About DB Client',
            Icons.info_outline_rounded,
            () => showAppAbout(context, ref),
          ),
        ],
      ),
    ];

/// Desktop menu bar.
class AppMenuBar extends ConsumerWidget {
  const AppMenuBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final keys = ref.watch(keyBindingsProvider);
    final itemStyle = MenuItemButton.styleFrom(
      textStyle: const TextStyle(fontSize: 12.5),
      minimumSize: const Size(220, 34),
    );
    return MenuBar(
      style: const MenuStyle(
        backgroundColor: WidgetStatePropertyAll(Colors.transparent),
        elevation: WidgetStatePropertyAll(0),
        padding: WidgetStatePropertyAll(EdgeInsets.zero),
      ),
      children: [
        for (final (title, entries) in appMenus(context, ref))
          SubmenuButton(
            style: SubmenuButton.styleFrom(
              textStyle: const TextStyle(fontSize: 12.5),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 30),
            ),
            menuChildren: [
              for (final e in entries)
                MenuItemButton(
                  style: itemStyle,
                  leadingIcon: Icon(e.icon, size: 16),
                  trailingIcon: e.shortcut == null
                      ? null
                      : Text(
                          keys.label(e.shortcut!),
                          style: TextStyle(
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                  onPressed: e.onPressed,
                  child: Text(e.label),
                ),
            ],
            child: Text(title),
          ),
      ],
    );
  }
}

/// The same menus in one overflow button, for the phone layout.
class AppOverflowMenu extends ConsumerWidget {
  const AppOverflowMenu({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final menus = appMenus(context, ref);
    return PopupMenuButton<VoidCallback>(
      tooltip: 'Menu',
      icon: const Icon(Icons.more_vert_rounded),
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        for (final (i, (_, entries)) in menus.indexed) ...[
          if (i > 0) const PopupMenuDivider(),
          for (final e in entries)
            PopupMenuItem(
              value: e.onPressed,
              child: ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(e.icon, size: 18),
                title: Text(e.label),
              ),
            ),
        ],
      ],
    );
  }
}
