import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../pages/playlist_editor.dart';
import 'playing_track.dart';
import 'track_drag.dart';

bool _canReference(DidlItem track, MediaServer server) =>
    track.serverUdn == server.udn && track.id.isNotEmpty && track.isAudio;

bool _supportsAppend(Set<String> actions) => actions.contains(ContentDirectory.createReferenceAction);

/// Remote UPnP changes need W. The Subsonic bridge checks each account instead.
bool canWriteServerPlaylists(MediaServer server) {
  final app = AppServices.instance;
  if (!app.serverPlaylists.value) return false;
  final home = server.homeId;
  final location = server.device.location;
  if (home == null) return server.via == null && !HomeProxy.isHomeUrl(location);
  if (home.isEmpty || server.via == null) return false;
  final proxy = app.homes.proxy;
  if (!server.device.isSubsonicBridge && !proxy.canWrite(home)) return false;

  // The description, action list and control endpoint must use the same paired server.
  final base = proxy.base(home);
  final path = location.pathSegments;
  if (path.length < 4 || path[3].isEmpty) return false;
  final prefix = '${base.path}/u/${path[3]}/';
  final service = server.contentDirectory.service;
  bool throughHome(Uri url) => url.scheme == base.scheme && url.authority == base.authority &&
      url.path.startsWith(prefix);
  return throughHome(location) && throughHome(service.scpdUrl) && throughHome(service.controlUrl);
}

/// A menu entry for a track that can be referenced on its originating server.
Widget? serverPlaylistAction(BuildContext context, DidlItem? track) {
  final udn = track?.serverUdn;
  if (track == null || udn == null || !AppServices.instance.serverPlaylists.value) return null;
  final server = AppServices.instance.registry.server(udn);
  if (server == null || !canWriteServerPlaylists(server) || !_canReference(track, server)) return null;
  return _playlistAction(context, server, server.contentDirectory.playlistActions(),
      supports: _supportsAppend,
      icon: Icons.playlist_add_outlined, label: 'Add to server playlist',
      open: (_) => showPlaylistPicker(context, server, track));
}

/// Manage a writable playlist using the actions advertised by its server.
Widget? serverPlaylistMenu(BuildContext context, MediaServer server, DidlContainer playlist,
    {VoidCallback? onRemoved, VoidCallback? onRenamed}) {
  if (!playlist.isWritablePlaylist || !canWriteServerPlaylists(server)) return null;
  final directory = server.contentDirectory;
  // Favorites accepts track references but is not a user playlist.
  if (server.homeId != null && server.device.isSubsonicBridge && !playlist.id.startsWith('playlist/')) return null;
  Future<Set<String>> supportedActions() async {
    if (server.homeId == null && !await isLocalAddress(directory.service.controlUrl.authority)) return const <String>{};
    final advertised = await directory.playlistActions();
    return server.device.isGerbera ? advertised : advertised.difference({
      ContentDirectory.reorderPlaylistAction, ContentDirectory.updatePlaylistAction, ContentDirectory.movePlaylistAction,
    });
  }
  final actions = supportedActions();
  Future<void> change({required bool rename}) async {
    try {
      if (!await confirmPlaylistChange(context, directory, playlist, rename: rename)) return;
      (rename ? onRenamed : onRemoved)?.call();
    } on Object catch (e) {
      debugPrint('Could not confirm playlist change: $e');
      if (context.mounted) {
        final message = rename && e is UpnpActionException && e.code == 702
            ? 'The playlist name changed on the server. Refreshing the folder.'
            : 'Could not confirm ${rename ? 'the new name' : 'deletion'}. Refreshing the folder.';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      }
    }
    server.playlistChanged(playlist.parentId, playlist.id);
  }
  return Column(mainAxisSize: MainAxisSize.min, children: [
    _playlistAction(context, server, actions,
      supports: (names) => names.contains(ContentDirectory.reorderPlaylistAction) ||
          names.contains(ContentDirectory.updatePlaylistAction) || names.contains(ContentDirectory.deletePlaylistAction),
      icon: Icons.edit_outlined, label: 'Edit playlist',
      open: (names) async {
        final result = await Navigator.push<PlaylistEditResult>(context, MaterialPageRoute(
          builder: (_) => PlaylistEditor(playlist: playlist, directory: directory, actions: names),
        ));
        if (result == PlaylistEditResult.deleted) onRemoved?.call();
        if (result != null) server.playlistChanged(playlist.parentId, playlist.id);
      }),
    _playlistAction(context, server, actions,
      supports: (names) => names.contains(ContentDirectory.renamePlaylistAction),
      icon: Icons.drive_file_rename_outline, label: 'Rename playlist…',
      open: (_) => change(rename: true)),
    _playlistAction(context, server, actions,
      supports: (names) => names.contains(ContentDirectory.movePlaylistAction),
      icon: Icons.drive_file_move, label: 'Move playlist…',
      open: (_) async {
        final moved = await _showPicker(context, _PlaylistPicker.move(server: server, source: playlist));
        if (moved == 1) onRemoved?.call();
      }),
    _playlistAction(context, server, actions,
      supports: (names) => names.contains(ContentDirectory.deletePlaylistAction),
      icon: Icons.delete_outline, label: 'Delete playlist',
      open: (_) => change(rename: false)),
  ]);
}

Widget _playlistAction(BuildContext context, MediaServer server, Future<Set<String>> actions, {
  required bool Function(Set<String>) supports,
  required IconData icon,
  required String label,
  required void Function(Set<String>) open,
}) =>
    FutureBuilder<Set<String>>(
    future: actions,
    builder: (sheet, snapshot) {
      final names = snapshot.data;
      if (names == null || !supports(names)) return const SizedBox.shrink();
      return ListTile(
        leading: Icon(icon),
        title: Text(label),
        onTap: () {
          Navigator.pop(sheet);
          if (context.mounted && canWriteServerPlaylists(server)) open(names);
        },
      );
    },
  );

/// The existing track rows become checkboxes only while choosing tracks.
typedef PlaylistTrackChoice = ({bool checked, VoidCallback? toggle, Widget Function(BuildContext, Widget) wrap});

class PlaylistTrackList extends StatefulWidget {
  final MediaServer server;
  final List<DidlObject> tracks;
  final Widget Function(PlaylistTrackChoice? Function(DidlItem, int) choice, int playingIndex) builder;
  const PlaylistTrackList({super.key, required this.server, required this.tracks, required this.builder});

  @override
  State<PlaylistTrackList> createState() => _PlaylistTrackListState();
}

class _PlaylistTrackListState extends State<PlaylistTrackList> {
  Set<String>? _selected;
  late final _range = TrackRangeSelection(setState, (index) {
    if (index >= widget.tracks.length) return null;
    final item = widget.tracks[index];
    return item is DidlItem && _canReference(item, widget.server) ? item.id : null;
  });

  @override
  void dispose() {
    _range.dispose();
    super.dispose();
  }

  Future<void> _add(List<DidlItem> tracks) async {
    final handled = await _pickForTracks(context, widget.server, tracks);
    if (!mounted || handled == 0) return;
    setState(() {
      _selected?.removeAll(tracks.take(handled).map((track) => track.id));
      if (_selected?.isEmpty == true) _selected = null;
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: AppServices.instance.serverPlaylists,
    builder: (context, _, _) {
      final eligible = widget.tracks.whereType<DidlItem>().where((track) => _canReference(track, widget.server));
      return FutureBuilder<Set<String>>(
        future: canWriteServerPlaylists(widget.server) && eligible.isNotEmpty
            ? widget.server.contentDirectory.playlistActions() : null,
        builder: (context, snapshot) {
          final supported = snapshot.connectionState != ConnectionState.none &&
              snapshot.hasData && _supportsAppend(snapshot.data!);
          final selected = supported ? _selected : null;
          final remaining = {...?selected};
          final ordered = remaining.isEmpty ? const <DidlItem>[] :
              eligible.where((track) => remaining.remove(track.id)).toList();
          PlaylistTrackChoice? choice(DidlItem track, int index) {
            if (selected == null) return null;
            final allowed = _canReference(track, widget.server);
            return (
              checked: selected.contains(track.id),
              toggle: allowed ? () => _range.toggle(selected, track.id) : null,
              wrap: (context, tile) => TrackDrag.row(index,
                  child: _range.listen(context, index, selected, enabled: allowed, child: tile)),
            );
          }
          return Column(children: [
            if (supported && selected == null)
              Align(alignment: Alignment.centerRight, child: TextButton.icon(
                onPressed: () => setState(() => _selected = {}),
                icon: const Icon(Icons.checklist), label: const Text('Select tracks'),
              ))
            else if (selected != null)
              Row(children: [
                IconButton(tooltip: 'Cancel selection', icon: const Icon(Icons.close),
                    onPressed: _range.active ? null : () => setState(() => _selected = null)),
                Expanded(child: Text('${ordered.length} selected')),
                TextButton.icon(onPressed: _range.active || ordered.isEmpty ? null : () => _add(ordered),
                    icon: const Icon(Icons.playlist_add), label: const Text('Add to playlist')),
              ]),
            Expanded(child: PlayingTrackList(
              tracks: widget.tracks,
              builder: (playingIndex) => widget.builder(choice, playingIndex),
            )),
          ]);
        },
      );
    },
  );
}

typedef _SaveResult = ({String message, int handled});

Future<void> showPlaylistPicker(BuildContext context, MediaServer server, DidlItem track) async {
  await _pickForTracks(context, server, [track]);
}

/// Returns the number of tracks to remove from the selection. A lost response
/// may already have written the current track, so it must be checked by hand.
Future<int> _pickForTracks(BuildContext context, MediaServer server, List<DidlItem> tracks) async {
  if (!canWriteServerPlaylists(server) ||
      tracks.isEmpty || !tracks.every((track) => _canReference(track, server))) {
    return 0;
  }
  return _showPicker(context, _PlaylistPicker(server: server, tracks: tracks));
}

Future<int> _showPicker(BuildContext context, _PlaylistPicker picker) async {
  final result = await showDialog<_SaveResult>(
    context: context,
    barrierDismissible: false,
    builder: (_) => picker,
  );
  if (result != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result.message)));
  }
  return result?.handled ?? 0;
}

class _PlaylistPicker extends StatefulWidget {
  final MediaServer server;
  final List<DidlItem> tracks;
  final DidlContainer? source;
  const _PlaylistPicker({required this.server, required this.tracks}) : source = null;
  const _PlaylistPicker.move({required this.server, required DidlContainer this.source}) : tracks = const [];

  @override
  State<_PlaylistPicker> createState() => _PlaylistPickerState();
}

typedef _FolderContents = ({List<DidlContainer> entries, int? nextStart});

class _PlaylistPickerState extends State<_PlaylistPicker> {
  ContentDirectory get _directory => widget.server.contentDirectory;
  final _parents = <String, PlaylistDestination?>{};
  final _children = <String?, List<PlaylistDestination>>{};
  final _searches = <String?, StreamSubscription<PlaylistDestination>>{};
  final _failed = <String?>{};
  final _finished = <String?>{};
  LastPlaylistDestination? _remembered;
  PlaylistDestination? _destination;
  Future<_FolderContents>? _listing;
  DidlContainer? _playlist;
  static const _rowHeight = 56.0;
  final _scroll = ScrollController(keepScrollOffset: false);
  int? _revealIndex;
  final _name = TextEditingController();
  final _nameFocus = FocusNode();
  final _back = <PlaylistDestination?>[];
  final _forward = <PlaylistDestination?>[];
  bool _creating = false;
  String? _error;
  bool _writing = false;
  late bool _selectSoleFolder;

  @override
  void initState() {
    super.initState();
    if (widget.source == null) _remembered = AppServices.instance.lastPlaylistDestination(widget.server);
    _selectSoleFolder = widget.server.device.isGerbera && _remembered == null;
    _discover(null);
  }

  @override
  void dispose() {
    _name.dispose();
    _nameFocus.dispose();
    _scroll.dispose();
    for (final search in _searches.values) {
      search.cancel();
    }
    super.dispose();
  }

  PlaylistDestination _recordFolder(PlaylistDestination? parent, PlaylistDestination found) {
    final choice = (
      folder: found.folder,
      canCreate: found.canCreate,
      ancestors: [...?parent?.ancestors, if (parent != null) parent.folder, ...found.ancestors],
    );
    if (!_parents.containsKey(choice.folder.id)) {
      _parents[choice.folder.id] = parent;
      (_children[parent?.folder.id] ??= []).add(choice);
    }
    return choice;
  }

  void _discover(PlaylistDestination? parent, {BrowseResult? firstPage}) {
    final id = parent?.folder.id;
    if (_finished.contains(id) || _searches.containsKey(id)) return;
    _failed.remove(id);
    _searches[id] = _directory.playlistDestinations(
      below: id, device: widget.server.device, active: () => mounted, firstPage: firstPage, forMove: widget.source != null,
    ).listen((found) {
      if (!mounted || _parents.containsKey(found.folder.id)) return;
      setState(() {
        final choice = _recordFolder(parent, found);
        if (_selectSoleFolder && _parents.length > 1) {
          _selectSoleFolder = false;
          // A second destination ends the nested uniqueness check. Its other
          // siblings will be loaded normally if the user opens this folder.
          if (parent != null) _searches.remove(id)?.cancel();
        }
        final wanted = _remembered;
        if (widget.server.device.isSubsonicBridge && parent == null) {
          _destination = choice;
          if (wanted != null && !listEquals(choice.folderPath, wanted.path)) _remembered = null;
          _reload();
          return;
        }
        if (wanted == null) return;
        final path = choice.folderPath;
        if (path.length > wanted.path.length || !listEquals(path, wanted.path.sublist(0, path.length))) return;
        if (path.length == wanted.path.length) {
          _destination = choice;
          _reload();
        } else {
          _discover(choice);
        }
      });
    }, onError: (Object error) {
      debugPrint('Could not find playlist destinations: $error');
      if (mounted) {
        setState(() {
          _selectSoleFolder = false;
          _searches.remove(id);
          _failed.add(id);
        });
      }
    }, onDone: () {
      if (mounted) {
        setState(() {
          _searches.remove(id);
          _finished.add(id);
        });
        final only = _children[null]?.singleOrNull;
        if (_selectSoleFolder && only != null) {
          if (parent == null) {
            // Root discovery stops at writable folders. One may contain another.
            _discover(only);
          } else {
            _open(only);
          }
        }
      }
    }, cancelOnError: true);
  }

  Future<_FolderContents> _load(PlaylistDestination destination, {_FolderContents? previous}) async {
    final folderId = destination.folder.id;
    final entries = [...?previous?.entries];
    var start = previous?.nextStart ?? 0;
    while (true) {
      final page = await _directory.browse(folderId, start: start);
      if (!mounted || _destination != destination) return (entries: entries, nextStart: null);
      if (start == 0 && !widget.server.device.isSubsonicBridge) _discover(destination, firstPage: page);
      final wanted = _remembered;
      for (final entry in page.childContainers(folderId).where((entry) => entry.isWritablePlaylist)) {
        entries.add(entry);
        if (entry.id == wanted?.playlist && entry.title == wanted?.playlistTitle) {
          _selectPlaylist(entry);
          _revealIndex = entries.length - 1;
        }
      }
      final next = page.nextStart(start);
      if (wanted == null || _playlist != null || next == null) {
        _remembered = null;
        return (entries: entries, nextStart: next);
      }
      start = next;
    }
  }

  void _reload({_FolderContents? previous}) {
    if (previous == null) {
      _selectPlaylist(null);
    } else {
      _revealIndex = previous.entries.length;
    }
    final destination = _destination;
    _listing = destination == null ? null : _load(destination, previous: previous);
    // A cached server error can arrive before FutureBuilder subscribes next frame.
    // It still receives the same result and displays the retry action.
    _listing?.ignore();
  }

  void _selectPlaylist(DidlContainer? playlist, {bool creating = false}) {
    _playlist = playlist;
    _revealIndex = null;
    _name.text = playlist?.title ?? '';
    _creating = creating;
  }

  void _travel(List<PlaylistDestination?> from, List<PlaylistDestination?> to) {
    to.add(_destination);
    _open(from.removeLast(), fromHistory: true);
  }

  void _open(PlaylistDestination? destination, {bool fromHistory = false}) {
    _nameFocus.unfocus();
    setState(() {
      if (!fromHistory) {
        _back.add(_destination);
        _forward.clear();
      }
      _selectSoleFolder = false;
      _remembered = null;
      _destination = destination;
      _error = null;
      if (widget.source == null) {
        _reload();
      } else if (destination != null) {
        _discover(destination);
      }
    });
  }

  bool _compactLandscape(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return size.height < 480 && size.width >= 500;
  }

  // Keep the field mounted outside the scrolling destinations. A landscape
  // keyboard can leave room for only one row.
  Widget _nameActions(BuildContext context, Widget field, List<Widget> actions, {Widget? newPlaylist}) {
    final inline = _compactLandscape(context);
    return SizedBox(
      width: 520,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Row(children: [
          Expanded(child: field),
          ?newPlaylist,
          if (inline) ...actions,
        ]),
        if (!inline) OverflowBar(alignment: MainAxisAlignment.end, children: actions),
      ]),
    );
  }

  Future<void> _newFolder(PlaylistDestination parent) async {
    var title = '';
    final name = await showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(builder: (context, update) => AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.all(8),
        actionsPadding: const EdgeInsets.all(8),
        title: const Text('New folder'),
        actions: [_nameActions(context, TextField(
          autofocus: true, decoration: const InputDecoration(labelText: 'Folder name'),
          onChanged: (value) => update(() => title = value.trim()),
          onSubmitted: (_) { if (title.isNotEmpty) Navigator.pop(dialog, title); },
        ), [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
          FilledButton(onPressed: title.isEmpty ? null : () => Navigator.pop(dialog, title), child: const Text('Create')),
        ])],
      )),
    );
    if (name == null || !mounted || _writing || parent != _destination || !canWriteServerPlaylists(widget.server)) return;
    setState(() {
      _writing = true;
      _error = null;
    });
    final parentId = parent.folder.id;
    final server = widget.server;
    final directory = server.contentDirectory;
    String? id;
    try {
      id = await directory.createFolder(parentId, name);
      server.playlistChanged(parentId, id);
      if (!mounted) return;
      final folder = await directory.metadata(id);
      if (folder is! DidlContainer || folder.id != id || id == parentId || folder.parentId != parentId ||
          folder.isPlaylist || !folder.canCreatePlaylist) {
        throw const FormatException('The new folder is not a writable playlist destination');
      }
      if (mounted) _open(_recordFolder(parent, (folder: folder, ancestors: const [], canCreate: true)));
    } on Object catch (error) {
      debugPrint('Could not open new playlist folder: $error');
      if (mounted) {
        setState(() {
          _error = id == null ? 'Could not confirm folder creation. Check the folder before retrying.'
              : 'Created “$name”, but could not open it as a playlist destination.';
          _finished.remove(parentId);
          _discover(parent);
        });
      }
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<void> _move(DidlContainer source, PlaylistDestination destination) async {
    final folder = destination.folder;
    final app = AppServices.instance;
    if (_writing || !canWriteServerPlaylists(widget.server) || folder.id == source.parentId || !destination.canCreate) return;
    setState(() {
      _writing = true;
      _error = null;
    });
    final server = widget.server;
    DidlContainer? conflict;
    var sent = false;
    var id = source.id;
    var moved = false;
    late String message;
    try {
      conflict = await _directory.playlistMoveConflict(source, folder);
      if (!mounted) return;
      if (conflict != null) {
        final path = [...destination.ancestors, folder].map((part) => part.title).join(' / ');
        final overwrite = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            scrollable: true,
            title: const Text('Overwrite playlist?'),
            content: Text('“${source.title}” already exists in “$path”. Moving it here will replace the existing playlist.'),
            actions: [
              TextButton(autofocus: true, onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Overwrite')),
            ],
          ),
        );
        if (overwrite != true) return;
      }
      if (!mounted || !canWriteServerPlaylists(widget.server)) return;
      sent = true;
      id = await _directory.movePlaylist(source.id, folder.id, replaceId: conflict?.id);
      moved = true;
      await app.rememberPlaylistDestination(server, destination, id, source.title);
      message = 'Moved “${source.title}” to “${folder.title}”';
    } on Object catch (error) {
      debugPrint('Server playlist move failed: $error');
      if (!sent) {
        _error = 'Could not verify a safe destination. Check the folder or choose another one.';
        return;
      }
      message = switch (error) {
        UpnpActionException(code: 800) => 'The playlist or destination changed on the server. Check both folders.',
        UpnpActionException(code: 402) => 'Choose a different writable folder for this playlist.',
        _ => 'Could not confirm the move. Check both folders before retrying.',
      };
    } finally {
      if (!sent && mounted) setState(() => _writing = false);
    }
    server.playlistChanged(source.parentId, source.id);
    server.playlistChanged(folder.id, conflict?.id ?? id);
    if (mounted) Navigator.pop(context, (message: message, handled: moved ? 1 : 0));
  }

  Future<void> _save() async {
    final playlist = _playlist;
    final name = playlist?.title ?? _name.text.trim();
    if (_writing || !canWriteServerPlaylists(widget.server) ||
        (playlist == null && (!_creating || name.isEmpty || _destination?.canCreate != true))) {
      return;
    }
    setState(() => _writing = true);
    final server = widget.server;
    final tracks = widget.tracks;
    final destination = _destination!;
    final folderId = destination.folder.id;
    String? id = playlist?.id;
    var added = 0;
    late _SaveResult result;
    try {
      id ??= await server.contentDirectory.createPlaylist(folderId, name);
      for (final track in tracks) {
        await server.contentDirectory.addToPlaylist(id, track.id);
        added++;
      }
      final what = tracks.length == 1 ? '“${tracks.single.title}”' : '${tracks.length} tracks';
      result = (message: 'Added $what to “$name”', handled: added);
    } on Object catch (e) {
      debugPrint('Server playlist write failed: $e');
      final detail = playlist == null && id != null ? 'Created “$name”. ' : '';
      if (tracks.length == 1 || id == null) {
        if (id != null) server.playlistChanged(folderId, id);
        // A lost response can follow a successful write. Require a fresh choice.
        if (!mounted) return;
        setState(() {
          _error = '${detail}Could not finish saving. Check the playlist before retrying.';
          _writing = false;
          _reload();
        });
        return;
      }
      result = (message: '${detail}Confirmed $added of ${tracks.length} tracks in “$name”. '
          'Check whether “${tracks[added].title}” was added before selecting it again.', handled: added + 1);
    }
    server.playlistChanged(folderId, id);
    await AppServices.instance.rememberPlaylistDestination(server, destination, id, name);
    if (mounted) Navigator.pop(context, result);
  }

  Widget _navigation({required bool compact}) {
    final current = _destination;
    final path = <String, PlaylistDestination>{};
    for (var folder = current; folder != null; folder = _parents[folder.folder.id]) {
      path[folder.folder.id] = folder;
    }
    final controls = [
      IconButton(
        tooltip: 'Back', icon: const Icon(Icons.arrow_back),
        onPressed: _writing || _back.isEmpty ? null : () => _travel(_back, _forward),
      ),
      IconButton(
        tooltip: 'Forward', icon: const Icon(Icons.arrow_forward),
        onPressed: _writing || _forward.isEmpty ? null : () => _travel(_forward, _back),
      ),
      IconButton(
        tooltip: 'Up one level', icon: const Icon(Icons.arrow_upward),
        onPressed: current == null || _writing ? null : () => _open(_parents[current.folder.id]),
      ),
      if (widget.source == null && current != null && current.canCreate && current.folder.canCreateFolder)
        if (compact || MediaQuery.sizeOf(context).width < 380)
          IconButton(
            tooltip: 'New folder', icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: _writing ? null : () => _newFolder(current),
          )
        else
          Expanded(child: Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _writing ? null : () => _newFolder(current),
              icon: const Icon(Icons.create_new_folder_outlined),
              label: const Text('New folder'),
            ),
          )),
    ];
    final location = [
      IconButton(
        tooltip: 'Select a folder', icon: const Icon(Icons.home_outlined),
        onPressed: current == null || _writing ? null : () => _open(null),
      ),
      if (current == null)
        const Expanded(child: Text('Select a folder'))
      else
        Expanded(child: Align(
          alignment: Alignment.centerLeft,
          child: SingleChildScrollView(
            key: ValueKey(current.folder.id),
            scrollDirection: Axis.horizontal,
            reverse: true,
            child: Row(children: [
              for (final part in [...current.ancestors, current.folder]) ...[
                const Icon(Icons.chevron_right, size: 16),
                if (path[part.id] case final destination?)
                  TextButton(
                    onPressed: _writing || destination == current ? null : () => _open(destination),
                    child: Text(part.title),
                  )
                else
                  Text(part.title, style: Theme.of(context).textTheme.bodySmall),
              ],
            ]),
          ),
        )),
    ];
    return compact ? Row(children: [...controls, ...location])
        : Column(children: [Row(children: controls), Row(children: location)]);
  }

  Widget _entries(_FolderContents? contents, {required int visibleRows}) {
    final id = _destination?.folder.id;
    final folders = [...?_children[id]]..sort((a, b) => a.folder.title.compareTo(b.folder.title));
    final playlists = contents?.entries ?? const <DidlContainer>[];
    final count = folders.length + playlists.length;
    final rows = count + (contents?.nextStart == null ? 0 : 1);
    if (rows == 0) {
      if (_searches.containsKey(id) || _failed.contains(id)) return const SizedBox.shrink();
      if (_destination != null) return Text(widget.source == null ? 'No writable playlists here' : 'No writable subfolders.');
      return Text(widget.server.device.isSubsonicBridge
          ? 'No writable playlists on this server.' : 'No writable destination folders.');
    }

    // Wait for the list to be laid out. Folder discovery can still insert
    // rows above the remembered playlist or the next page of results.
    if (_revealIndex case final index?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _destination?.folder.id != id || _revealIndex != index || !_scroll.hasClients) return;
        if (!_searches.containsKey(id)) _revealIndex = null;
        final offset = (folders.length + index) * _rowHeight;
        _scroll.jumpTo(offset.clamp(0.0, _scroll.position.maxScrollExtent));
      });
    }
    return SizedBox(
      height: _rowHeight * rows.clamp(1, visibleRows),
      child: Scrollbar(
        controller: _scroll,
        thumbVisibility: rows > visibleRows,
        child: ListView.builder(
          key: ValueKey(id),
          controller: _scroll,
          padding: EdgeInsets.zero,
          itemExtent: _rowHeight,
          itemCount: rows,
          itemBuilder: (_, index) {
            if (index == count) {
              return TextButton(
                onPressed: _writing ? null : () => setState(() => _reload(previous: contents)),
                child: const Text('Load more'),
              );
            }
            if (index < folders.length) {
              final child = folders[index];
              final name = child.folder.title;
              final ambiguous = (index > 0 && folders[index - 1].folder.title == name) ||
                  (index + 1 < folders.length && folders[index + 1].folder.title == name);
              return ListTile(
                dense: true,
                leading: const Icon(Icons.folder_outlined),
                title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: ambiguous ? Text(child.ancestors.map((part) => part.title).join(' / '),
                    maxLines: 1, overflow: TextOverflow.ellipsis) : null,
                trailing: const Icon(Icons.chevron_right),
                onTap: _writing ? null : () => _open(child),
              );
            }
            final playlist = playlists[index - folders.length];
            final selected = _playlist?.id == playlist.id;
            return ListTile(
              key: ValueKey(playlist.id),
              selected: selected,
              selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
              leading: const Icon(Icons.playlist_play),
              title: Text(playlist.title, maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: selected ? const Icon(Icons.check) : null,
              onTap: _writing ? null : () {
                _nameFocus.unfocus();
                setState(() => _selectPlaylist(playlist));
              },
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_writing,
    child: FutureBuilder<_FolderContents>(
      future: _listing,
      builder: (context, snapshot) {
        final contents = snapshot.connectionState == ConnectionState.done ? snapshot.data : null;
        final flat = widget.server.device.isSubsonicBridge;
        final id = _destination?.folder.id;
        final destination = _destination;
        final source = widget.source;
        final loading = _listing != null && snapshot.connectionState == ConnectionState.waiting;
        final canCreate = contents != null && destination?.canCreate == true && !_writing;
        final canSave = !_writing && contents != null &&
            (_playlist != null || (canCreate && _creating && _name.text.trim().isNotEmpty));
        final compact = _compactLandscape(context);
        final cancel = TextButton(onPressed: _writing ? null : () => Navigator.pop(context), child: const Text('Cancel'));
        return AlertDialog(
          scrollable: true,
          insetPadding: const EdgeInsets.all(8),
          actionsPadding: const EdgeInsets.all(8),
          titlePadding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          titleTextStyle: Theme.of(context).textTheme.titleLarge,
          contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          title: Text(source == null ? 'Add to server playlist' : 'Move playlist'),
          content: SizedBox(
            width: 520,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(source?.title ?? (widget.tracks.length == 1
                    ? widget.tracks.single.title : '${widget.tracks.length} tracks selected'),
                    maxLines: compact ? 1 : 2, overflow: TextOverflow.ellipsis),
                if (!flat) _navigation(compact: compact),
                if (!compact) const Divider(),
                if ((_writing || loading || _searches.containsKey(id)) && ModalRoute.isCurrentOf(context) == true)
                  const LinearProgressIndicator(),
                if (destination != null && snapshot.hasError) ...[
                  const Text('Could not load this folder.'),
                  TextButton(onPressed: () => setState(_reload), child: const Text('Retry')),
                ] else if (!loading)
                  _entries(contents, visibleRows: compact ? 2 : 3),
                if (_failed.contains(id)) ...[
                  if (!flat) const Text('Could not load all destination folders.'),
                  TextButton(
                    onPressed: _writing ? null : () => setState(() => _discover(destination)),
                    child: Text(flat ? 'Retry playlists' : 'Retry folders'),
                  ),
                ],
                if (source != null && source.parentId == id)
                  const Text('This playlist is already in this folder. Choose another folder.')
                else if (source == null && destination != null && !destination.canCreate)
                  const Text('Choose an existing playlist in this folder.'),
                if (_error case final error?) ...[
                  const SizedBox(height: 12),
                  Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
              ],
            ),
          ),
          actions: [
            if (source != null) ...[
              cancel,
              FilledButton(
                onPressed: _writing || destination == null || !destination.canCreate || source.parentId == id
                    ? null : () => _move(source, destination),
                child: const Text('Move here'),
              ),
            ] else
              _nameActions(context, TextFormField(
                controller: _name,
                focusNode: _nameFocus,
                enabled: canCreate,
                decoration: const InputDecoration(labelText: 'Playlist name', border: OutlineInputBorder()),
                onChanged: (_) => setState(() {
                  _playlist = null;
                  _revealIndex = null;
                  _creating = true;
                }),
              ), [
                cancel,
                FilledButton(onPressed: canSave ? _save : null, child: Text(_creating ? 'Create and add' : 'Add')),
              ], newPlaylist: TextButton(
                onPressed: !canCreate ? null : () {
                  setState(() => _selectPlaylist(null, creating: true));
                  _nameFocus.requestFocus();
                },
                child: const Text('New'),
              )),
          ],
        );
      },
    ),
  );
}
