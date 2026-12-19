import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:flutter/foundation.dart' show ValueListenable, debugPrint, listEquals, visibleForTesting;
import 'package:flutter/widgets.dart' show IconData;
import 'package:minstrel_core/minstrel_core.dart';

import '../folder_shortcuts.dart';

/// One entry in the car's menus: a folder to open, a track to play, or both.
class CarNode {
  final String id;
  final String title;
  final String? subtitle;
  final Uri? art;
  final IconData? placeholder;
  final bool browsable;
  final bool playable;
  final bool current;

  const CarNode(this.id, this.title, {
    this.subtitle,
    this.art,
    this.placeholder,
    this.browsable = false,
    this.playable = false,
    this.current = false,
  });

  @override
  String toString() => 'CarNode($id, $title)';
}

typedef CarServer = ({String udn, String name, String? via, Uri? icon, IconData placeholder});

/// What the car library reads: the media servers and their content.
abstract class CarSource {
  List<CarServer> get servers;

  /// Fires when servers or their details may have changed.
  Stream<void> get changes;
  Future<BrowseResult> browse(String udn, String objectId, {int start = 0, int count = 200});

  /// The library search of server [udn] (see LibrarySearch).
  Future<LibrarySearchResult> search(String udn, String query);

  /// Every audio track under a container, for playing a whole album.
  Future<List<DidlItem>> tracks(String udn, String containerId);
}

typedef CarQueue = ({List<QueueEntry> entries, int? current});

/// What the car library controls.
abstract class CarPlayer {
  CarQueue get queue;
  Stream<void> get queueChanges;
  Future<void> playItems(List<DidlItem> items, int start);

  /// Resumes the current queue, optionally starting at a selected row.
  Future<bool> resume({int? index});
}

/// Places played from, for the car's History tab.
abstract class CarHistoryStore {
  List<String> load();
  Future<void> save(List<String> entries);
}

/// The library as Android Auto and CarPlay show it: a short, driving-safe
/// menu over the media servers, with audio only.
///
/// Library ids survive a restart. Queue rows belong to one live queue.
///
/// ```text
/// history, library, queue   the tabs
/// q|<occurrence>            an entry still in the queue
/// c|<udn>|<container id>    a server folder (0 is a server's top)
/// t|<udn>|<parent>|<item>|<row>   a track in a folder or playlist
/// a|<udn>|<object id>       a search result: an album plays whole
/// r|<node id>|<n>           a node that wouldn't load: opens it again
/// ```
class CarLibrary {
  /// The top level, which holds the tabs.
  static const top = '';
  static const history = 'history';
  static const library = 'library';
  static const queue = 'queue';

  /// Lists longer than this are cut short; the phone app and search are
  /// there for the rest. Android Auto asks for a whole list at once, so
  /// this is what it can reach, A–Z jump included.
  static const maxItems = 1000;
  static const _maxHistory = 12;

  final CarSource source;
  final CarPlayer player;
  final CarHistoryStore store;
  ValueListenable<bool>? playFromHereOnTap;
  ({FolderShortcuts folders, ContentDirectory directory})? Function(String udn)? folderShortcuts;

  CarLibrary(this.source, this.player, this.store) {
    var servers = source.servers;
    source.changes.listen((_) {
      final now = source.servers;
      if (listEquals(now, servers)) return;
      servers = now;
      _changed.add(library);
    });
    var previous = player.queue;
    player.queueChanges.listen((_) {
      final now = player.queue;
      if (now.current == previous.current && listEquals(now.entries, previous.entries)) return;
      if (now.entries.isEmpty != previous.entries.isEmpty) _changed.add(top);
      previous = now;
      _changed.add(queue);
    });
  }

  final _changed = StreamController<String>.broadcast();

  /// Ids whose children have changed, for the car to ask again: [top],
  /// [library], [history], [queue] or an open folder.
  Stream<String> get changed => _changed.stream;

  static String _folderId(String udn, String id) => _id(['c', udn, id]);

  void folderChanged(String udn, String parent) => _changed.add(_folderId(udn, parent));

  /// The top level: shown as tabs in Android Auto and CarPlay.
  List<CarNode> roots() => [
        if (store.load().isNotEmpty) const CarNode(history, 'Recent', browsable: true),
        const CarNode(library, 'Library', browsable: true),
        if (player.queue.entries.isNotEmpty) const CarNode(queue, 'Queue', browsable: true),
      ];

  // An entry keeps its id through a reorder. Removing it invalidates a
  // stale car row even when another occurrence has the same URL and title.
  final _queueIds = Expando<String>();
  int _nextQueueId = DateTime.now().microsecondsSinceEpoch;

  List<CarNode> _queue(int? page, int? pageSize) {
    final (:entries, :current) = player.queue;
    final count = min(pageSize ?? maxItems, maxItems);
    if (count <= 0 || (page ?? 0) < 0) return const [];
    // CarPlay can show only one short list. Keep the current row in view.
    // An explicit Android page always starts at its absolute offset.
    final length = page == null ? entries.length : min(entries.length, maxItems);
    final start = page == null && current != null && length > count
        ? (current - count ~/ 2).clamp(0, length - count)
        : (page ?? 0) * count;
    final end = min(start + count, length);
    return [
      for (var i = start; i < end; i++)
        _track(_queueIds[entries[i]] ??= _id(['q', '${_nextQueueId++}']), entries[i].item, current: i == current),
    ];
  }

  /// Folders that wouldn't load, by the id the car shows them under, each
  /// with the folder it stands for. Tried again in the background, and the
  /// car told to ask again once one loads: a driver back in signal should
  /// not have to find the row and press it.
  final _failed = <String, String>{};
  Timer? _retrying;
  int _attempt = 0;

  static const retryEvery = Duration(seconds: 10);

  /// Gives up after this many background tries; the row still works.
  static const _maxRetries = 30;
  int _retries = 0;

  Future<List<CarNode>> children(String id, {int? page, int? pageSize}) =>
      _children(id, shownAs: id, page: page, pageSize: pageSize);

  Future<List<CarNode>> _children(String id, {required String shownAs, int? page, int? pageSize}) async {
    if (id == history) return _history();
    if (id == queue) return _queue(page, pageSize);
    if (id == library) {
      return [
        for (final s in source.servers)
          CarNode(_folderId(s.udn, '0'), s.name,
              subtitle: s.via == null ? null : 'via ${s.via}', art: s.icon, placeholder: s.placeholder, browsable: true),
      ];
    }
    final parts = _parts(id);
    // Pressed after it failed: ask for the node it stands for, afresh.
    if (parts case ['r', final target, ...]) return _children(target, shownAs: id, page: page, pageSize: pageSize);
    if (parts.length != 3 || parts[0] != 'c') return const [];
    final udn = parts[1], containerId = parts[2];
    final start = page != null && pageSize != null ? page * pageSize : 0;
    final count = pageSize ?? maxItems;
    if (start < 0 || count <= 0 || start >= maxItems) return const [];
    try {
      final saved = folderShortcuts?.call(udn);
      if (saved != null && (containerId == '0' || pageSize != null)) {
        return await _serverMenu(udn, containerId, saved.folders, saved.directory, start, count);
      }
      final objects = await _listing(udn, containerId, start: start, count: count);
      return [for (final (i, o) in objects.indexed) ?_node(udn, containerId, o, start + i, saved?.folders)];
    } on Object {
      // Patchy coverage is the ordinary case at the wheel, and the queries
      // behind these menus time out quietly. An empty list is read as a
      // folder with nothing in it, so say what happened and give the driver
      // one thing to press.
      _failed[shownAs] = id;
      _retries = 0;
      _retrying ??= Timer.periodic(retryEvery, (_) => retryFailed());
      return [_trouble(id, udn)];
    }
  }

  /// Both cars open a shortcut as the original folder, so Back returns
  /// straight to the server. Only folders gain shortcuts, never video playback.
  Future<List<CarNode>> _serverMenu(
    String udn, String parent, FolderShortcuts folders, ContentDirectory directory, int start, int count,
  ) async {
    final root = await _listing(udn, parent);
    final links = parent == '0' ? folders.inCar : const <FolderShortcut>[];
    final direct = FolderShortcuts.promoted(links, root);
    Future<DidlContainer?> resolve(FolderShortcut link) async {
      final folder = direct[link.id];
      if (folder != null) return folder;
      try {
        return await FolderShortcuts.resolve(link, directory);
      } on Object catch (error) {
        // A missing shortcut must not hide the rest of the library.
        debugPrint('car: could not resolve a folder shortcut: $error');
        return null;
      }
    }

    final end = min(start + count, maxItems);
    final rows = <CarNode>[];
    // Avoid flooding the server with metadata requests for long collections.
    const batch = 4;
    for (var i = 0; i < links.length && rows.length < end; i += batch) {
      final targets = await Future.wait(links.skip(i).take(batch).map(resolve));
      for (final folder in targets.whereType<DidlContainer>()) {
        if (folders.showInCar(folder.id)) rows.add(_folder(udn, folder, shortcut: true));
      }
    }
    // Apply Android's page boundaries after promotion. Keep the original
    // row for track IDs, including repeated occurrences of the same track.
    for (final (i, o) in root.indexed) {
      if (rows.length >= end) break;
      if (o is DidlContainer && direct.containsKey(o.id)) continue;
      if (_node(udn, parent, o, i, folders) case final node?) rows.add(node);
    }
    return rows.skip(start).take(end - start).toList();
  }

  /// A folder that wouldn't load, as a row that asks for it again.
  CarNode _trouble(String id, String udn) {
    String? name;
    for (final s in source.servers) {
      if (s.udn == udn) name = s.name;
    }
    // The action goes on the title: it is the line a driver reads at a
    // glance, and the one thing to do here is press it. Why it is there
    // goes underneath, for whoever has a moment to look.
    // A new id each time: Android Auto keeps the lists it has loaded, and
    // pressing a row it has seen before could bring back the same failure
    // without asking again, which looked like a row that did nothing.
    return CarNode(_id(['r', id, '${_attempt++}']), 'Try again',
        subtitle: 'No connection — couldn\'t reach ${name ?? 'the server'}',
        browsable: true);
  }

  /// Tries each folder that wouldn't load again, and tells the car to ask
  /// again for those that now do.
  @visibleForTesting
  Future<void> retryFailed() async {
    for (final target in {..._failed.values}) {
      final [_, udn, containerId] = _parts(target);
      try {
        await source.browse(udn, containerId, count: 1);
      } on Object {
        continue;
      }
      final shown = [for (final e in _failed.entries) if (e.value == target) e.key];
      for (final id in shown) {
        _failed.remove(id);
        _changed.add(id);
      }
    }
    if (_failed.isEmpty || ++_retries >= _maxRetries) {
      _retrying?.cancel();
      _retrying = null;
    }
  }

  /// Artists, albums and tracks matching [query], from every server that
  /// can search.
  Future<List<CarNode>> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final out = <CarNode>[];
    final hits = <String, DidlItem>{};
    for (final s in source.servers) {
      final r = await _search(s.udn, q);
      for (final a in r.artists) {
        out.add(CarNode(_folderId(s.udn, a.id), a.title, art: a.albumArt, browsable: true));
      }
      for (final a in r.albums) {
        out.add(CarNode(_id(['a', s.udn, a.id]), a.title,
            subtitle: a.performer ?? a.composer, art: a.albumArt, playable: true));
      }
      for (final t in r.tracks) {
        final id = _id(['a', s.udn, t.id]);
        hits[id] = t;
        out.add(_track(id, t));
      }
    }
    _lastSearch = hits;
    return out;
  }

  /// Plays what a node stands for.
  Future<void> play(String id) async {
    final parts = _parts(id);
    switch (parts) {
      case ['q', _]:
        final at = player.queue.entries.indexWhere((e) => _queueIds[e] == id);
        if (at >= 0) await player.resume(index: at);
      case ['t', final udn, final parent, final item, ...final row]:
        final objects = await _listing(udn, parent);
        final tracks = objects.whereType<DidlItem>().where((i) => i.isAudio).toList();
        // The raw row distinguishes repeated IDs. Older car menus only
        // supplied the ID, and a server may have moved a track since.
        final index = int.tryParse(row.firstOrNull ?? '');
        final selected = index == null || index < 0 ? null : objects.elementAtOrNull(index);
        final at = selected is DidlItem && selected.id == item
            ? tracks.indexOf(selected)
            : tracks.indexWhere((t) => t.id == item);
        if (at < 0) return;
        if (playFromHereOnTap?.value == true || at == 0) {
          await player.playItems(tracks, at);
        } else {
          await player.playItems(tracks.sublist(at), 0);
        }
        await _remember(udn, parent, tracks[at]);
      // A found track plays alone: search results are an unrelated mix,
      // often from several servers, so the rest of them is no album to follow.
      case ['a', _, _] when _lastSearch.containsKey(id):
        await player.playItems([_lastSearch[id]!], 0);
      case ['c' || 'a', final udn, final container]:
        final tracks = await source.tracks(udn, container);
        if (tracks.isEmpty) return;
        await player.playItems(tracks, 0);
        await _remember(udn, container, tracks.first);
    }
  }

  /// Plays the best match for a spoken request: an album if one matches,
  /// otherwise the matching tracks. With nothing to go on, resumes.
  Future<void> playFromSearch(String query) async {
    final q = query.trim();
    if (q.isEmpty) {
      await player.resume();
      return;
    }
    for (final s in source.servers) {
      final r = await _search(s.udn, q);
      if (r.albums.isNotEmpty) return play(_id(['a', s.udn, r.albums.first.id]));
      if (r.tracks.isNotEmpty) {
        await player.playItems(r.tracks, 0);
        return;
      }
    }
  }

  /// Notes a folder the app played from, for the History tab.
  Future<void> remember(String udn, String containerId, String title, Uri? art) async {
    final entry = jsonEncode({'udn': udn, 'id': containerId, 'title': title, 'art': ?art?.toString()});
    final before = store.load();
    final list = [entry, ...before.where((e) => _key(e) != '$udn|$containerId')];
    await store.save(list.take(_maxHistory).toList());
    // The Recent tab appears with the first entry.
    if (before.isEmpty) _changed.add(top);
    _changed.add(history);
  }

  Future<void> _remember(String udn, String containerId, DidlItem first) async {
    // The folder's own title isn't at hand when playing a track; the album
    // is what a driver recognises anyway.
    await remember(udn, containerId, first.album ?? first.title, first.albumArt);
  }

  Map<String, DidlItem> _lastSearch = const {};

  /// The same search as on the phone: every word must match, accents and
  /// small misspellings allowed, so "play Haydn symphony 94" and "Dvorak"
  /// work by voice.
  Future<LibrarySearchResult> _search(String udn, String q) async {
    try {
      final r = await source.search(udn, spokenQuery(q));
      final folders = folderShortcuts?.call(udn)?.folders;
      bool visible(DidlContainer c) => folders?.showInCar(c.id) ?? true;
      return LibrarySearchResult(
          artists: r.artists.where(visible).toList(),
          albums: r.albums.where(FolderShortcuts.audioFolder).where(visible).toList(),
          tracks: r.tracks);
    } on Object {
      // A server without search, or one that's unreachable.
      return LibrarySearchResult.empty;
    }
  }

  Future<List<DidlObject>> _listing(String udn, String containerId, {int start = 0, int count = maxItems}) async {
    final items = <DidlObject>[];
    while (items.length < count) {
      final offset = start + items.length;
      final r = await source.browse(udn, containerId, start: offset, count: count - items.length);
      items.addAll(r.objects);
      if (r.nextStart(offset) == null) break;
    }
    return items;
  }

  List<CarNode> _history() => [
        for (final e in store.load())
          if (jsonDecode(e) case {'udn': final String udn, 'id': final String id, 'title': final String title} && final m)
            CarNode(_folderId(udn, id), title,
                art: m['art'] is String ? Uri.tryParse(m['art'] as String) : null, browsable: true),
      ];

  String? _key(String entry) {
    try {
      final m = jsonDecode(entry) as Map;
      return '${m['udn']}|${m['id']}';
    } on Object {
      return null;
    }
  }

  static CarNode _track(String id, DidlItem item, {bool current = false}) =>
      CarNode(id, item.title, subtitle: item.artistAndAlbum, art: item.albumArt, playable: true, current: current);

  CarNode _folder(String udn, DidlContainer c, {bool shortcut = false}) => CarNode(_folderId(udn, c.id), c.title,
      subtitle: _credits(c), art: c.albumArt, browsable: true,
      placeholder: shortcut ? FolderShortcuts.placeholder(c) : null);

  CarNode? _node(String udn, String parent, DidlObject o, int row, FolderShortcuts? folders) => switch (o) {
        DidlContainer c when folders?.visible(c) ?? FolderShortcuts.audioFolder(c) => _folder(udn, c),
        DidlItem i when i.isAudio => CarNode(_id(['t', udn, parent, i.id, '$row']), i.title,
            subtitle: _credits(i), art: i.albumArt, playable: true),
        _ => null, // video, pictures, anything else
      };

  static String? _credits(DidlObject o) {
    final parts = {o.composer, o.performer}.nonNulls.where((p) => p != o.title);
    return parts.isEmpty ? null : parts.join(' · ');
  }

  static String _id(List<String> parts) => parts.map(Uri.encodeComponent).join('|');
  static List<String> _parts(String id) => id.split('|').map(Uri.decodeComponent).toList();
}

/// A spoken request without the words around what to find: Google hands
/// over the whole phrase, and the search wants every word to match, so
/// "find Haydn symphony 104" found nothing. Drops a leading command ("find",
/// "search for", "play", "show me"...), a trailing "on Minstrel" or
/// "please", and "by" between a title and a name ("symphony 104 by Haydn").
String spokenQuery(String query) {
  var q = query.trim();
  q = q.replaceFirst(_spokenLead, '');
  q = q.replaceFirst(_spokenTail, '');
  q = q.replaceAll(_spokenBy, ' ');
  return q.trim();
}

final _spokenLead = RegExp(
    r'^(?:(?:hey|ok|okay|please|can you|could you|would you|i want to|i would like to|i.d like to|'
    r'find|search for|search|look for|look up|show me|play|play me|listen to|put on)\s+)+',
    caseSensitive: false);
final _spokenTail = RegExp(r'(?:\s+(?:on|in|with|using|from) minstrel)?(?:\s+please)?$', caseSensitive: false);
final _spokenBy = RegExp(r'\s+by\s+', caseSensitive: false);
