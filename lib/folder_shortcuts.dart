import 'package:flutter/material.dart' show IconData, Icons, ValueNotifier;
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Keep navigation targets on this device. Artwork URLs and playlist write
/// permissions come from the selected server on the current connection.
typedef FolderShortcut = ({String id, String parent, String title});

class FolderShortcuts extends ValueNotifier<List<FolderShortcut>> {
  final SharedPreferences _prefs;
  final String _key;
  void Function(String parent)? onCarChange;

  FolderShortcuts(this._prefs, this._key) : super(_read(_prefs, _key));

  static List<FolderShortcut> _read(SharedPreferences prefs, String key) {
    final stored = prefs.get(key);
    if (stored is! List || stored.any((part) => part is! String)) return const [];
    final parts = stored.cast<String>();
    final seen = {'', '0'};
    return List.unmodifiable([
      for (var i = 0; i + 2 < parts.length; i += 3)
        if (seen.add(parts[i])) (id: parts[i], parent: parts[i + 1], title: parts[i + 2]),
    ]);
  }

  int indexOf(String id) => value.indexWhere((s) => s.id == id);

  String _carKey(String id) => '$_key.car.${Uri.encodeComponent(id)}';

  /// Follow the server object across renames, shortcuts and ordinary rows.
  /// Read from the preferences cache without keeping a notifier per album.
  bool showInCar(String id, {bool byDefault = true}) => _prefs.getBool(_carKey(id)) ?? byDefault;

  List<FolderShortcut> get inCar => [for (final link in value) if (showInCar(link.id)) link];

  static bool audioFolder(DidlContainer folder) {
    final cls = folder.upnpClass.toLowerCase();
    return !cls.contains('photo') && !cls.contains('video') && !cls.contains('picture') && !cls.contains('image');
  }

  bool visible(DidlContainer folder) => showInCar(folder.id, byDefault: audioFolder(folder) || indexOf(folder.id) >= 0);

  Future<void> setVisible(String id, String parent, bool visible) async {
    if (!await _prefs.setBool(_carKey(id), visible)) throw Exception('Could not save folder visibility');
    notifyListeners();
    onCarChange?.call(parent);
    if (parent != '0' && indexOf(id) >= 0) onCarChange?.call('0');
  }

  Future<void> save(List<FolderShortcut> next) async {
    // Keep the drop position visible while the platform saves the order.
    final before = value;
    final pending = List<FolderShortcut>.unmodifiable(next);
    value = pending;
    try {
      final saved = await _prefs.setStringList(_key, [
        for (final s in pending) ...[s.id, s.parent, s.title],
      ]);
      if (!saved) throw StateError('Could not save folder shortcuts');
    } catch (_) {
      if (identical(value, pending)) value = before;
      rethrow;
    }
    onCarChange?.call('0');
  }

  static IconData placeholder(DidlContainer folder) => folder.isPlaylist ? Icons.queue_music : Icons.folder;

  /// A server can reuse a container ID under a different parent after a rebuild.
  static bool _matches(FolderShortcut link, DidlContainer folder) =>
      link.id == folder.id && (link.parent.isEmpty || folder.parentId == link.parent);

  /// Promote existing root folders without loading them or listing them twice.
  static Map<String, DidlContainer> promoted(List<FolderShortcut> links, Iterable<DidlObject> rows) {
    if (links.isEmpty) return const {};
    final byId = {for (final link in links) link.id: link};
    final direct = <String, DidlContainer>{};
    for (final folder in rows.whereType<DidlContainer>()) {
      final link = byId[folder.id];
      if (link != null && _matches(link, folder)) direct[folder.id] = folder;
    }
    return direct;
  }

  static Future<DidlContainer?> resolve(FolderShortcut link, ContentDirectory directory) async {
    final target = await directory.metadata(link.id);
    return target is DidlContainer && _matches(link, target) ? target : null;
  }
}
