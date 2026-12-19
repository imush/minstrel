import 'dart:math' show pi;

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../boolean_preference.dart';
import '../folder_shortcuts.dart';

/// Tap the car without opening the folder or its action sheet.
class CarFolderButton extends StatelessWidget {
  final FolderShortcuts folders;
  final String id;
  final String parent;
  final DidlContainer? folder;

  CarFolderButton(this.folders, DidlContainer target, {super.key})
      : id = target.id, parent = target.parentId, folder = target;

  CarFolderButton.shortcut(this.folders, FolderShortcut link, {super.key})
      : id = link.id, parent = link.parent, folder = null;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: folders,
    builder: (context, _) {
      final shown = folder == null ? folders.showInCar(id) : folders.visible(folder!);
      final colors = Theme.of(context).colorScheme;
      final color = shown ? colors.primary : colors.onSurfaceVariant;
      return Semantics(
        toggled: shown,
        child: IconButton(
          tooltip: shown ? 'Hide in car' : 'Show in car',
          onPressed: () => saveSetting(context, folders.setVisible(id, parent, !shown)),
          icon: Stack(alignment: Alignment.center, children: [
            Icon(Icons.directions_car_outlined, size: 20, color: color),
            if (!shown) Transform.rotate(
              angle: -pi / 4,
              child: Container(width: 23, height: 4, decoration: BoxDecoration(
                color: color, border: Border.all(color: colors.surface),
              )),
            ),
          ]),
        ),
      );
    },
  );
}

/// The menu and the drag handle both use the final position after removal.
Future<void> updateShortcut(ScaffoldMessengerState messenger, FolderShortcuts shortcuts,
    FolderShortcut folder, int? destination, {bool announce = false}) async {
  final index = shortcuts.indexOf(folder.id);
  if (index == destination || (index < 0 && destination == null)) return;
  final next = [...shortcuts.value];
  if (index >= 0) next.removeAt(index);
  if (destination != null) next.insert(destination, folder);
  try {
    await shortcuts.save(next);
    if (messenger.mounted && announce) {
      messenger.showSnackBar(SnackBar(content: Text(index >= 0 ? 'Shortcut removed' : 'Shortcut added')));
    }
  } on Object catch (error) {
    debugPrint('Could not update shortcuts: $error');
    if (messenger.mounted) {
      messenger.showSnackBar(const SnackBar(content: Text('Could not save shortcuts. Please try again.')));
    }
  }
}

/// Folder actions on the device, independent of server playlist permissions.
class ShortcutActions extends StatelessWidget {
  final FolderShortcuts shortcuts;
  final FolderShortcut folder;
  final bool atRoot;

  const ShortcutActions({super.key, required this.shortcuts, required this.folder, required this.atRoot});

  @override
  Widget build(BuildContext context) {
    final list = shortcuts.value;
    final index = shortcuts.indexOf(folder.id);
    final pinned = index >= 0;
    Widget action(IconData icon, String label, int? destination) => ListTile(
      leading: Icon(icon),
      title: Text(label),
      onTap: () async {
        final messenger = ScaffoldMessenger.of(context);
        Navigator.pop(context);
        await updateShortcut(messenger, shortcuts, folder, destination, announce: !atRoot);
      },
    );
    if (!pinned) return action(Icons.shortcut, 'Add shortcut', list.length);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (atRoot && index > 0) action(Icons.arrow_upward, 'Move shortcut up', index - 1),
      if (atRoot && index < list.length - 1) action(Icons.arrow_downward, 'Move shortcut down', index + 1),
      action(Icons.link_off, 'Remove shortcut', null),
    ]);
  }
}
