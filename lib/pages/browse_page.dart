import 'dart:async';

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../boolean_preference.dart';
import '../folder_shortcuts.dart';
import '../playback/audio_handler.dart';
import '../playback/output.dart';
import '../widgets/cover_art.dart';
import '../widgets/menu_sheet.dart';
import '../widgets/mini_player.dart';
import '../widgets/output_button.dart';
import '../widgets/playing_track.dart';
import '../widgets/playlist_picker.dart';
import '../widgets/queue_actions.dart';
import '../widgets/relay_prompt.dart';
import '../widgets/shortcut_actions.dart';
import '../widgets/track_drag.dart';
import '../widgets/track_info.dart';
import 'search_page.dart';

/// One level of a server's browse tree. MinimServer trees go many levels
/// deep (Composer > name > Work > Performer > ...), so this page simply
/// pushes itself again for each container.
/// One step of the trail that led to the page being shown.
typedef BrowseCrumb = ({String id, String title});

class BrowsePage extends StatefulWidget {
  final MediaServer server;
  final String containerId;
  final String title;
  final DidlContainer? playlist;

  /// Artwork for this container, handed down by whoever pushed the page so the
  /// album image can be shown before the tracks have loaded. Falls back to the
  /// first track's art when the caller had none (search, car, a deep link).
  final Uri? albumArt;

  /// Ancestors, outermost first, excluding this page. Empty means there is
  /// nothing above us on the stack, so no breadcrumb is offered.
  final List<BrowseCrumb> path;

  const BrowsePage(
      {super.key,
      required this.server,
      required this.containerId,
      required this.title,
      this.albumArt,
      this.path = const []}) : playlist = null;

  BrowsePage.forContainer({super.key, required this.server, required DidlContainer container, this.path = const []})
      : containerId = container.id,
        title = container.title,
        albumArt = container.albumArt,
        playlist = container.isPlaylist ? container : null;

  @override
  State<BrowsePage> createState() => _BrowsePageState();
}

class _BrowsePageState extends State<BrowsePage> {
  static const _pageSize = 100;

  final _objects = <DidlObject>[];
  final _playlistSiblings = <(String, Uri), List<DidlObject>>{};
  final _shortcutMetadata = <String, Future<DidlContainer?>>{};
  bool get _atRoot => widget.containerId == '0';
  FolderShortcuts get _shortcuts => AppServices.instance.folderShortcuts(widget.server);

  /// The page being fetched, which callers wait for rather than start
  /// another.
  Future<void>? _loading;
  bool _refreshPending = false;
  bool _done = false;
  Object? _error;

  /// What the list is filtered by; null while the filter field is closed.
  String? _filter;
  late StreamSubscription<void> _playlistChanges;
  DidlContainer? _playlist;
  String get _title => _playlist?.title ?? widget.title;

  @override
  void initState() {
    super.initState();
    _watchPlaylist();
    _loadMore();
  }

  void _watchPlaylist() {
    _playlist = widget.playlist;
    _playlistChanges = widget.server.changesToPlaylistFolder(widget.containerId).listen((_) => _loadMore(refresh: true));
  }

  @override
  void didUpdateWidget(BrowsePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.server != oldWidget.server || widget.containerId != oldWidget.containerId) {
      _playlistChanges.cancel();
      _watchPlaylist();
      _clearRows();
      _done = false;
      _error = null;
      _loadMore(refresh: true);
    }
  }

  @override
  void dispose() {
    _playlistChanges.cancel();
    super.dispose();
  }

  bool get _isCurrent => mounted && ModalRoute.of(context)?.isCurrent == true;
  Object get _listId => (widget.server, widget.containerId, _filter);

  void _setFilter(String? text) {
    setState(() => _filter = text);
    // The filter covers the whole list, not just the pages seen so far.
    if (text != null && text.isNotEmpty) unawaited(_loadPages());
  }

  Future<void> _loadPages() async {
    while (mounted && (_loading != null || (!_done && _error == null))) {
      await _loadMore();
    }
  }

  List<DidlObject> get _shown {
    // Keep every raw server object for paging. Collapse only a unique container/file
    // pair exposing the same playlist file in the same folder, even across pages.
    final pairedFiles = {
      for (final group in _playlistSiblings.values)
        if (group.length == 2 && group.any((o) => o is DidlContainer))
          ...group.whereType<DidlItem>(),
    };
    final words = foldForSearch(_filter ?? '').split(' ').where((w) => w.isNotEmpty).toList();
    if (words.isEmpty && pairedFiles.isEmpty) return _objects;
    return _objects.where((o) {
      if (pairedFiles.contains(o)) return false;
      if (words.isEmpty) return true;
      final text = foldForSearch([
        o.title,
        if (o is DidlItem) ...[?o.performer, ?o.composer, ?o.album],
        if (o is DidlContainer) ...[?o.performer, ?o.composer],
      ].join(' '));
      return words.every(text.contains);
    }).toList();
  }

  void _clearRows() {
    _objects.clear();
    _playlistSiblings.clear();
    _shortcutMetadata.clear();
  }

  /// Share the pending request with filters and playback. A playlist edit
  /// during paging must start again at page zero before those callers resume.
  Future<void> _loadMore({bool refresh = false}) {
    final loading = _loading;
    if (loading != null) {
      if (refresh) _refreshPending = true;
      return loading;
    }
    if (_done && !refresh) return Future.value();
    return _loading = _fetchPage(refresh).whenComplete(() async {
      _loading = null;
      if (!mounted) return;
      if (_refreshPending) {
        _refreshPending = false;
        await _loadMore(refresh: true);
      } else {
        setState(() {});
      }
    });
  }

  Future<void> _fetchPage(bool refresh) async {
    // A playlist edit can refresh a folder while its child is open. Keep
    // the old rows until the entire previously loaded range is ready.
    final source = widget;
    bool current() => mounted && widget.server == source.server && widget.containerId == source.containerId;
    final rows = <DidlObject>[];
    var done = false;
    try {
      do {
        final start = refresh ? rows.length : _objects.length;
        final page = await source.server.contentDirectory
            .browse(source.containerId, start: start, count: _pageSize);
        if (!current()) return;
        rows.addAll(page.objects);
        done = page.nextStart(start) == null;
      } while (refresh && !done && rows.length < _objects.length);
      _done = done;
      _error = null;
    } on Object catch (e) {
      if (!current()) return;
      _done = false;
      _error = e;
    }
    if (refresh) _clearRows();
    _objects.addAll(rows);
    for (final o in rows) {
      final resource = o.playlistResource;
      if (resource != null && o.parentId.isNotEmpty) {
        (_playlistSiblings[(o.parentId, resource.uri)] ??= []).add(o);
      }
    }
  }

  /// All items in this container, loading any pages not yet fetched.
  Future<List<DidlItem>> _allItems({bool shownOnly = false}) async {
    await _loadPages();
    return (shownOnly ? _shown : _objects).whereType<DidlItem>().where((i) => i.isAudio).toList();
  }

  Future<(List<DidlItem>, int)> _from(DidlItem item, {bool wholeList = false}) async {
    final listId = _listId;
    final items = await _allItems(shownOnly: wholeList);
    // A playlist can list the same server ID more than once. Use the
    // actual row from this listing, and never restart a refreshed list.
    final at = mounted && _listId == listId ? items.indexOf(item) : -1;
    if (at < 0) return (const <DidlItem>[], -1);
    // Explicit "from here" actions still use only this track and the rest.
    return wholeList || at == 0 ? (items, at) : (items.sublist(at), 0);
  }

  Future<void> _start(List<DidlItem> items, [int start = 0]) async {
    if (items.isEmpty || !mounted) return;
    if (!await playTracks(context, items, start)) return;
    // Shown in the car's Recent tab.
    unawaited(AppServices.instance.car
        .remember(widget.server.udn, widget.containerId, _title, items[start].albumArt));
  }

  // A move can assign a different object ID. Never keep editing the old location.
  void _leavePlaylist() {
    if (!_isCurrent) return;
    _playlistChanges.cancel();
    Navigator.pop(context);
  }

  Future<void> _refreshPlaylist() async {
    final previous = _playlist;
    if (!mounted || previous == null) return;
    try {
      final updated = await widget.server.contentDirectory.metadata(previous.id);
      if (!mounted || _playlist != previous) return;
      if (updated is DidlContainer && updated.isPlaylist && updated.id == previous.id) {
        setState(() => _playlist = updated);
        return;
      }
    } on Object catch (error) {
      debugPrint('Could not refresh renamed playlist: $error');
    }
    if (_playlist == previous) _leavePlaylist();
  }

  Future<void> _playAll() async => _start(await _allItems());

  Future<void> _playFromHere(DidlItem item, {bool wholeList = false}) async {
    final (tracks, at) = await _from(item, wholeList: wholeList);
    if (!mounted) return;
    if (_error != null || at < 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not load all remaining tracks. Please try again.')),
      );
      return;
    }
    await _start(tracks, at);
  }

  @override
  Widget build(BuildContext context) {
    final artwork = AppServices.instance.trackArtwork;
    return ListenableBuilder(
      listenable: _atRoot ? Listenable.merge([artwork, _shortcuts]) : artwork,
      builder: (context, child) => _buildPage(context, artwork.value, child),
    );
  }

  Widget _buildPage(BuildContext context, bool trackArtwork, Widget? _) {
    final items = _objects.whereType<DidlItem>().where((i) => i.isPlayable).toList();
    final hasItems = items.any((i) => i.isAudio);
    final shown = _shown;
    final filtering = _filter != null;
    final links = _atRoot && !filtering ? _shortcuts.value : const <FolderShortcut>[];
    if (!filtering) _shortcutMetadata.removeWhere((id, _) => _shortcuts.indexOf(id) < 0);
    // Keep the original result intact for paging, filtering and playing.
    final promoted = FolderShortcuts.promoted(links, shown);
    final rows = promoted.isEmpty ? shown : shown.where((o) => o is! DidlContainer || !promoted.containsKey(o.id)).toList();
    // A page of tracks with no folders shows the album art once at the top.
    // Check the contents because some servers report albums as plain folders.
    final isLeaf = hasItems && !_objects.any((o) => o is DidlContainer);
    final playlist = _playlist;
    final headerArt = playlist?.albumArt ?? widget.albumArt ?? (hasItems ? items.first.albumArt : null);
    final canManage = playlist?.isWritablePlaylist == true && AppServices.instance.serverPlaylists.value;
    final showHeader = isLeaf && headerArt != null;
    final listId = _listId;
    void open(Widget page) => pushKeepingScrollPosition(context, page, sameList: () => _listId == listId);

    Widget folder(DidlContainer c, {Widget? shortcut}) => ContainerTile(
      container: c,
      folders: _shortcuts,
      shortcut: shortcut,
      placeholder: FolderShortcuts.placeholder(c),
      onMore: () => showQueueActions(context,
          title: c.title,
          playlist: c,
          shortcutActions: c.id.isEmpty || c.id == '0' ? null : ShortcutActions(
            shortcuts: _shortcuts, folder: (id: c.id, parent: c.parentId, title: c.title), atRoot: _atRoot,
          ),
          playlistActions: serverPlaylistMenu(context, widget.server, c),
          tracks: () => widget.server.contentDirectory.collectTracks(c.id)),
      onTap: () => open(BrowsePage.forContainer(
        server: widget.server,
        container: c,
        path: [...widget.path, (id: widget.containerId, title: _title)],
      )),
    );

    Widget shortcut(FolderShortcut link, int index) {
      final marker = links.length > 1
          ? reorderHandle(index, key: ValueKey('drag-${link.id}'), label: 'Move shortcut')
          : const Icon(Icons.shortcut, size: 16, semanticLabel: 'Shortcut');
      final direct = promoted[link.id];
      if (direct != null) return folder(direct, shortcut: marker);
      return FutureBuilder<DidlContainer?>(
        future: link.parent == '0' && _objects.isEmpty && _loading != null
            ? null
            : _shortcutMetadata.putIfAbsent(link.id, () => FolderShortcuts.resolve(link, widget.server.contentDirectory)),
        builder: (context, snapshot) {
          final waiting = snapshot.connectionState != ConnectionState.done;
          final target = waiting ? null : snapshot.data;
          if (target != null) return folder(target, shortcut: marker);
          void manage() => showMenuSheet<void>(context,
              builder: (_) => ShortcutActions(shortcuts: _shortcuts, folder: link, atRoot: true));
          return ListTile(
            leading: const CoverArt(null, placeholder: Icons.folder),
            title: Text(link.title),
            subtitle: waiting ? null : const Text('Folder unavailable. Tap to retry.'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              CarFolderButton.shortcut(_shortcuts, link),
              IconButton(tooltip: 'More', icon: const Icon(Icons.more_vert), onPressed: manage),
              marker,
            ]),
            onLongPress: manage,
            onTap: waiting ? null : () => setState(() {
              _shortcutMetadata.remove(link.id);
            }),
          );
        },
      );
    }

    Widget listing(IndexedWidgetBuilder buildRow) {
      final contents = SliverChildBuilderDelegate(buildRow,
          childCount: (showHeader ? 1 : 0) + rows.length + (_done ? 0 : 1), semanticIndexOffset: links.length);
      if (!_atRoot) return ListView.custom(primary: true, childrenDelegate: contents);
      // One scroll position, but only the shortcut prefix accepts drops.
      return CustomScrollView(primary: true, slivers: [
        if (links.isNotEmpty) SliverReorderableList(
          itemCount: links.length,
          itemBuilder: (_, index) => KeyedSubtree(
            key: ValueKey((widget.server, links[index].id)),
            child: shortcut(links[index], index),
          ),
          proxyDecorator: (child, _, _) => Material(elevation: 6, child: child),
          onReorderItem: (from, to) => updateShortcut(ScaffoldMessenger.of(context), _shortcuts, links[from], to),
        ),
        SliverSafeArea(top: false, left: false, right: false, sliver: SliverList(delegate: contents)),
      ]);
    }

    return Scaffold(
      appBar: AppBar(
        title: filtering
            ? TextField(
                autofocus: true,
                decoration: InputDecoration(hintText: 'Filter $_title', border: InputBorder.none),
                onChanged: _setFilter,
              )
            : _TitleBar(title: _title, path: widget.path),
        actions: [
          if (filtering)
            IconButton(tooltip: 'Close filter', icon: const Icon(Icons.close), onPressed: () => _setFilter(null))
          else if (_objects.length > 12 || !_done)
            IconButton(tooltip: 'Filter', icon: const Icon(Icons.filter_list), onPressed: () => _setFilter('')),
          if (!filtering) _SearchButton(server: widget.server, onOpen: open),
          const OutputButton(),
          if (hasItems && !filtering)
            IconButton(
              tooltip: 'Play all',
              icon: const Icon(Icons.play_arrow),
              onPressed: _playAll,
            ),
          if (!filtering && (hasItems || playlist?.playlistResource != null || canManage))
            IconButton(
              tooltip: 'More',
              icon: const Icon(Icons.more_vert),
              onPressed: () => showQueueActions(context,
                  title: _title, playNowLabel: 'Play all', tracks: _allItems, audio: hasItems,
                  playlist: playlist,
                  playlistActions: playlist == null ? null : serverPlaylistMenu(context, widget.server, playlist,
                      onRemoved: _leavePlaylist, onRenamed: _refreshPlaylist)),
            ),
        ],
      ),
      body: _error != null && _objects.isEmpty
          ? _ErrorView(error: _error!, homeId: widget.server.homeId, onRetry: () {
              setState(() => _error = null);
              _loadMore();
            })
          : PlaylistTrackList(
              key: PageStorageKey(listId),
              server: widget.server,
              tracks: rows,
              builder: (choice, playingIndex) => NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n.metrics.extentAfter < 800) _loadMore();
                  return false;
                },
                child: listing((context, rawIndex) {
                  if (showHeader && rawIndex == 0) {
                    // The name lives here rather than only in the app bar: with
                    // five actions and a back button there is almost nothing
                    // left for a title up there, and album names are long
                    // ("Di..." was all that fitted). Here it gets two full
                    // lines, and the app bar is free to stay short.
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                      child: Column(children: [
                        CoverArt(headerArt, size: 160),
                        const SizedBox(height: 12),
                        Text(
                          _title,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ]),
                    );
                  }
                  final i = showHeader ? rawIndex - 1 : rawIndex;
                  if (i >= rows.length) {
                    // A page that failed part of the way down a long list.
                    // The spinner would otherwise turn for ever over a list
                    // that has quietly stopped growing, which is what patchy
                    // coverage looks like from here.
                    if (_error != null) {
                      return Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(children: [
                          Text(
                            isConnectionError(_error!)
                                ? 'Couldn\'t load the rest of this list.\n'
                                    'The connection timed out.'
                                : 'Couldn\'t load the rest of this list.\n$_error',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 16),
                          FilledButton.tonalIcon(
                            onPressed: () {
                              setState(() => _error = null);
                              _loadMore();
                            },
                            icon: const Icon(Icons.refresh),
                            label: const Text('Try again'),
                          ),
                        ]),
                      );
                    }
                    // A server can return a short page that does not fill the screen.
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && _error == null) _loadMore();
                    });
                    return const Padding(
                      padding: EdgeInsets.all(24),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  return switch (rows[i]) {
                    DidlContainer c => folder(c),
                    DidlItem item => ItemTile(
                        item: item,
                        playlistChoice: choice(item, i),
                        playing: i == playingIndex,
                        trackDetails: AppServices.instance.trackDetails,
                        // Video is listed so you can see it is there, and
                        // greyed because Minstrel plays music. Opening it
                        // is a job for a player built for video.
                        enabled: item.isAudio,
                        showArtwork: trackArtwork,
                        onTap: () => AppServices.instance.playFromHereOnTap.value
                            ? _playFromHere(item, wholeList: true)
                            : _start([item]),
                        onMore: () => showQueueActions(context,
                            title: item.title,
                            track: item,
                            playNowLabel: 'Play',
                            playNow: () => _start([item]),
                            fromHere: item.isAudio ? () async => (await _from(item)).$1 : null,
                            playFromHere: item.isAudio ? () => _playFromHere(item) : null,
                            info: () => showTrackInfo(context, item),
                            tracks: () async => [item],
                            audio: item.isAudio),
                      ),
                  };
                }),
              ),
            ),
      bottomNavigationBar: MiniPlayer(onOpen: open),
    );
  }
}

/// A tap in an already loaded list keeps its order and exact occurrence.
Future<bool> playTappedTrack(BuildContext context, List<DidlItem> items, int index) =>
    AppServices.instance.playFromHereOnTap.value
        ? playTracks(context, items, index)
        : playTracks(context, [items[index]], 0);

/// Plays [items] from [start], reporting a player out of reach or tracks it
/// can't play. Returns whether playback started.
Future<bool> playTracks(BuildContext context, List<DidlItem> items, int start) async {
  final player = AppServices.instance.player;
  final messenger = ScaffoldMessenger.of(context);
  try {
    await player.playItems(items, start);
  } on Object catch (e) {
    if (!isConnectionError(e)) rethrow;
    // Typically a player at home, chosen before leaving the house.
    messenger.showSnackBar(SnackBar(
      content: Text('Can\'t reach ${player.output.name}. Choose another output to play here.'),
    ));
    return false;
  }
  // Tracks from a paired home need this phone to pass them on; ask, then
  // start again with the whole request so they fall into place in order.
  var offer = RelayOffer.declined;
  if (player.needRelay.isNotEmpty && context.mounted) {
    offer = await offerRelay(context);
    if (offer == RelayOffer.allowed) {
      try {
        await player.playItems(items, start);
        warnIfPlayerCannotReachUs(messenger);
      } on Object catch (e) {
        if (!isConnectionError(e)) rethrow;
      }
    }
  }
  reportLeftOut(messenger, player, offer);
  return true;
}

/// Moves playback to [out], and when tracks from a paired home can only
/// reach it through this phone, asks about that and brings them back if
/// allowed. Switching used to leave them out without a word, so a switch in
/// the middle of a track from such a home simply stopped.
Future<void> switchOutputAsking(BuildContext context, Output out) async {
  final app = AppServices.instance;
  final player = app.player;
  final messenger = ScaffoldMessenger.of(context);
  var offer = RelayOffer.declined;
  try {
    await player.switchOutput(out, requestRelay: () async {
      if (!context.mounted) return null;
      offer = await offerRelay(context, rendererId: out.id);
      return offer == RelayOffer.allowed && context.mounted ? app.outputFor(out.id) : null;
    });
  } on Object catch (error) {
    if (context.mounted) messenger.showSnackBar(SnackBar(content: Text('Could not switch to ${out.name}: $error')));
    return;
  }
  if (player.pendingRenderer.value?.udn == out.id) return;
  if (player.output.id != out.id) {
    if (offer == RelayOffer.unavailable && context.mounted) {
      messenger.showSnackBar(SnackBar(content: Text('This device has no address on a network that ${out.name} can reach.')));
    }
    return;
  }
  if (offer == RelayOffer.allowed) warnIfPlayerCannotReachUs(messenger);
  if (offer != RelayOffer.allowed && player.needRelay.isNotEmpty && context.mounted) {
    offer = await offerRelay(context);
    if (offer == RelayOffer.allowed) {
      try {
        await player.carryOverLeftOut();
        warnIfPlayerCannotReachUs(messenger);
      } on Object catch (e) {
        if (!isConnectionError(e)) rethrow;
      }
    }
  }
  reportLeftOut(messenger, player, offer);
}

/// Says what was left out of the queue and why. Three different reasons,
/// and the one that sounds like the player's fault usually isn't. Agreeing
/// to relay and it not working must not read the same as saying no.
void reportLeftOut(
    ScaffoldMessengerState messenger, MinstrelAudioHandler player, RelayOffer offer) {
  final name = player.output.name;
  final notes = [
    if (player.needRelay.isNotEmpty)
      offer == RelayOffer.unavailable
          ? 'This device has no address on this network that $name can fetch from, '
              'so your home library can\'t be passed on from here'
          : '${player.needRelay.length} track(s) not played: $name can\'t reach your home library',
    if (player.skipped.isNotEmpty)
      '${player.skipped.length} track(s) skipped: $name can\'t play them',
  ];
  if (notes.isNotEmpty) messenger.showSnackBar(SnackBar(content: Text(notes.join('. '))));
}

/// Opens a search of the whole library, on servers that can search.
/// The app bar title. One level deep it is just text; deeper in it becomes a
/// button opening the trail, so you can jump several levels back at once
/// instead of tapping Back repeatedly.
///
/// Deliberately a menu rather than a breadcrumb bar: a bar costs a row of
/// vertical space on every screen, and the same testers asking for this asked
/// for denser listings in the same breath.
class _TitleBar extends StatelessWidget {
  final String title;
  final List<BrowseCrumb> path;

  const _TitleBar({required this.title, required this.path});

  @override
  Widget build(BuildContext context) {
    if (path.isEmpty) return Text(title);
    return PopupMenuButton<int>(
      tooltip: 'Go back to',
      position: PopupMenuPosition.under,
      // Pop (depth - index) routes. No route names needed: the pages are a
      // plain stack, so counting down is enough and leaves the ancestors'
      // scroll positions intact.
      onSelected: (index) {
        var n = path.length - index;
        Navigator.of(context).popUntil((_) => n-- <= 0);
      },
      itemBuilder: (context) => [
        for (final (i, crumb) in path.indexed)
          PopupMenuItem<int>(
            value: i,
            child: Row(children: [
              SizedBox(width: 16.0 * i),
              if (i > 0) const Icon(Icons.subdirectory_arrow_right, size: 16),
              const SizedBox(width: 4),
              Flexible(child: Text(crumb.title, overflow: TextOverflow.ellipsis)),
            ]),
          ),
      ],
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Flexible(child: Text(title, overflow: TextOverflow.ellipsis)),
        const Icon(Icons.arrow_drop_down),
      ]),
    );
  }
}

class _SearchButton extends StatefulWidget {
  final MediaServer server;
  final ValueChanged<Widget> onOpen;

  const _SearchButton({required this.server, required this.onOpen});

  @override
  State<_SearchButton> createState() => _SearchButtonState();
}

class _SearchButtonState extends State<_SearchButton> {
  late final _supported = widget.server.search.supported.catchError((_) => false);

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _supported,
        builder: (context, snap) => snap.data != true
            ? const SizedBox.shrink()
            : IconButton(
                tooltip: 'Search ${widget.server.name}',
                icon: const Icon(Icons.search),
                onPressed: () => widget.onOpen(SearchPage(server: widget.server)),
              ),
      );
}

class ContainerTile extends StatelessWidget {
  final DidlContainer container;
  final FolderShortcuts? folders;
  final Widget? shortcut;
  final VoidCallback onTap;
  final VoidCallback onMore;

  /// Shown when the container has no artwork.
  final IconData placeholder;

  const ContainerTile(
      {super.key, required this.container, required this.onTap, required this.onMore,
      this.placeholder = Icons.folder, this.shortcut, this.folders});

  @override
  Widget build(BuildContext context) {
    final album = container.upnpClass.startsWith(LibrarySearch.albumClass);
    if (!album) return _tile(album: false, showDetails: true);
    return ValueListenableBuilder<bool>(
      valueListenable: AppServices.instance.albumDetails,
      builder: (_, showDetails, _) => _tile(album: true, showDetails: showDetails),
    );
  }

  Widget _tile({required bool album, required bool showDetails}) {
    final subtitle = [
      if (container.composer != null && container.composer != container.title) container.composer!,
      if (container.performer != null && container.performer != container.title) container.performer!,
      if (container.date != null) container.date!.split('-').first,
    ].join(' · ');
    final hasDetails = showDetails && subtitle.isNotEmpty;
    return ListTile(
      minTileHeight: album ? (hasDetails ? 64 : 60) : null,
      minVerticalPadding: album && hasDetails ? 10 : null,
      horizontalTitleGap: album ? 12 : null,
      leading: CoverArt(container.albumArt, placeholder: placeholder),
      title: Text(container.title),
      subtitle: hasDetails ? Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis) : null,
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (container.childCount != null) Text('${container.childCount}'),
        if (folders != null && container.id.isNotEmpty && container.id != '0') CarFolderButton(folders!, container),
        IconButton(tooltip: 'More', icon: const Icon(Icons.more_vert), onPressed: onMore),
        ?shortcut,
      ]),
      onTap: onTap,
      onLongPress: onMore,
    );
  }
}

class ItemTile extends StatelessWidget {
  /// Whether the row can be played. Video is shown but not offered.
  final bool enabled;
  final bool showArtwork;
  final bool playing;

  final DidlItem item;
  final PlaylistTrackChoice? playlistChoice;
  final TrackDetailsPreference trackDetails;
  final VoidCallback onTap;
  final VoidCallback onMore;

  const ItemTile(
      {super.key,
      required this.item,
      required this.trackDetails,
      required this.onTap,
      required this.onMore,
      this.playlistChoice,
      this.showArtwork = false,
      this.playing = false,
      this.enabled = true});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: trackDetails.changes,
        builder: _buildRow,
      );

  Widget _buildRow(BuildContext context, Widget? _) {
    final choice = playlistChoice;
    final tile = TrackTile(
      dense: true,
      title: item.title,
      subtitle: trackDetails.subtitleFor(item),
      number: item.trackNumber,
      artUri: item.albumArt,
      duration: item.duration,
      showArtwork: showArtwork && item.isAudio,
      playing: playing,
      checked: choice?.checked == true,
      action: choice != null
          ? Checkbox(visualDensity: VisualDensity.compact, value: choice.checked, onChanged: choice.toggle == null ? null : (_) => choice.toggle!())
          : IconButton(
              tooltip: 'More',
              icon: const Icon(Icons.more_vert),
              visualDensity: VisualDensity.compact,
              onPressed: onMore,
            ),
      enabled: choice == null ? enabled : choice.toggle != null,
      onTap: choice == null ? onTap : choice.toggle,
      onLongPress: choice == null ? onMore : null,
    );
    return choice == null ? tile : choice.wrap(context, tile);
  }
}

class _ErrorView extends StatelessWidget {
  final Object error;
  final String? homeId;
  final VoidCallback onRetry;

  const _ErrorView({required this.error, required this.onRetry, this.homeId});

  /// For a server behind a home, the home's own account of the failure is
  /// more use than the SOAP error that results from it.
  String get _message {
    final status = homeId == null ? null : AppServices.instance.homes.proxy.status(homeId!);
    if (status == null || status.state == HomeState.connected) {
      // Away from home this is usually the cellular link, not the server.
      return isConnectionError(error)
          ? 'Couldn\'t reach the server.\nThe connection timed out.'
          : 'The server didn\'t respond.\n$error';
    }
    return [status.problem?.message ?? LaunchpadProblem.unreachable.message, ...status.tried].join('\n');
  }

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.cloud_off, size: 48),
            const SizedBox(height: 12),
            Text(_message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(onPressed: onRetry, child: const Text('Try again')),
          ]),
        ),
      );
}
