import 'dart:async';

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../boolean_preference.dart';
import '../playback/audio_handler.dart';
import '../playback/output.dart';
import '../widgets/cover_art.dart';
import '../widgets/mini_player.dart';
import '../widgets/output_button.dart';
import '../widgets/playing_track.dart';
import '../widgets/playlist_picker.dart';
import '../widgets/queue_actions.dart';
import '../widgets/relay_prompt.dart';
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

  /// The page being fetched, which callers wait for rather than start
  /// another.
  Future<void>? _loading;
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
    _playlistChanges = widget.server.changesToPlaylistFolder(widget.containerId).listen((_) => _reload());
  }

  @override
  void didUpdateWidget(BrowsePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.server != oldWidget.server || widget.containerId != oldWidget.containerId) {
      _playlistChanges.cancel();
      _watchPlaylist();
      _reload();
    }
  }

  @override
  void dispose() {
    _playlistChanges.cancel();
    super.dispose();
  }

  bool get _isCurrent => mounted && ModalRoute.of(context)?.isCurrent == true;

  Future<void> _openContainer(DidlContainer child, ScrollableState list) async {
    final offset = list.position.pixels;
    final loaded = _objects.length;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => BrowsePage.forContainer(
          server: widget.server,
          container: child,
          path: [...widget.path, (id: widget.containerId, title: _title)],
        ),
      ),
    );
    // A breadcrumb can pop several pages. Only restore the list we return to.
    if (!_isCurrent || !list.mounted) return;
    void restore() {
      final position = list.position;
      final target = offset.clamp(position.minScrollExtent, position.maxScrollExtent).toDouble();
      if (position.pixels != target) position.jumpTo(target);
    }

    // A refresh can leave only the first page. Moving to its end lets the
    // lazy list lay out the next rows and update its estimated scroll range.
    restore();
    if (offset > list.position.maxScrollExtent && _objects.length < loaded && !_done) {
      await _loadPages(limit: loaded);
      await WidgetsBinding.instance.endOfFrame;
      if (_isCurrent && list.mounted) restore();
    }
  }

  void _setFilter(String? text) {
    setState(() => _filter = text);
    // The filter covers the whole list, not just the pages seen so far.
    if (text != null && text.isNotEmpty) unawaited(_loadPages());
  }

  Future<void> _loadPages({int? limit}) async {
    while (!_done && _error == null && mounted && (limit == null || _objects.length < limit)) {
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

  Future<void> _reload() async {
    await _loading;
    if (!mounted) return;
    setState(() {
      _objects.clear();
      _playlistSiblings.clear();
      _done = false;
      _error = null;
    });
    await _loadMore();
  }

  /// Fetches the next page. While one is on its way this returns it, so
  /// [_loadPages] waits for it instead of spinning.
  Future<void> _loadMore() {
    if (_done) return Future.value();
    return _loading ??= _fetchPage().whenComplete(() {
      _loading = null;
      if (mounted) setState(() {});
    });
  }

  Future<void> _fetchPage() async {
    try {
      final start = _objects.length;
      final page = await widget.server.contentDirectory
          .browse(widget.containerId, start: start, count: _pageSize);
      _objects.addAll(page.objects);
      for (final o in page.objects) {
        final resource = o.playlistResource;
        if (resource != null && o.parentId.isNotEmpty) {
          (_playlistSiblings[(o.parentId, resource.uri)] ??= []).add(o);
        }
      }
      _done = page.nextStart(start) == null;
      _error = null;
    } on Object catch (e) {
      _error = e;
    }
  }

  /// All items in this container, loading any pages not yet fetched.
  Future<List<DidlItem>> _allItems() async {
    await _loadPages();
    return _objects.whereType<DidlItem>().where((i) => i.isAudio).toList();
  }

  /// This track and the ones after it in the listing.
  Future<List<DidlItem>> _from(DidlItem item) async {
    final items = await _allItems();
    // A playlist can list the same server ID more than once. Use the
    // actual row from this listing, and never restart a refreshed list.
    final at = items.indexOf(item);
    if (at < 0) return const [];
    return at == 0 ? items : items.sublist(at);
  }

  /// Replaces the queue with [items] and starts at the top of it.
  Future<void> _start(List<DidlItem> items) async {
    if (items.isEmpty || !mounted) return;
    if (!await playTracks(context, items, 0)) return;
    // Shown in the car's Recent tab.
    unawaited(AppServices.instance.car
        .remember(widget.server.udn, widget.containerId, _title, items.first.albumArt));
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

  Future<void> _playFromHere(DidlItem item) async {
    final tracks = await _from(item);
    if (!mounted) return;
    if (_error != null || tracks.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not load all remaining tracks. Please try again.')),
      );
      return;
    }
    await _start(tracks);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: AppServices.instance.trackArtwork,
        builder: _buildPage,
      );

  Widget _buildPage(BuildContext context, bool trackArtwork, Widget? _) {
    final items = _objects.whereType<DidlItem>().where((i) => i.isPlayable).toList();
    final hasItems = items.any((i) => i.isAudio);
    final shown = _shown;
    final filtering = _filter != null;
    // A page of tracks with no folders shows the album art once at the top.
    // Check the contents because some servers report albums as plain folders.
    final isLeaf = hasItems && !_objects.any((o) => o is DidlContainer);
    final playlist = _playlist;
    final headerArt = playlist?.albumArt ?? widget.albumArt ?? (hasItems ? items.first.albumArt : null);
    final canManage = playlist?.isWritablePlaylist == true && AppServices.instance.serverPlaylists.value;
    final showHeader = isLeaf && headerArt != null;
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
          if (!filtering) _SearchButton(server: widget.server),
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
              key: PageStorageKey((widget.server, widget.containerId, _filter)),
              server: widget.server,
              tracks: shown,
              builder: (choice, playingIndex) => NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n.metrics.extentAfter < 800) _loadMore();
                return false;
              },
              child: ListView.builder(
                itemCount: (showHeader ? 1 : 0) + shown.length + (_done ? 0 : 1),
                itemBuilder: (context, rawIndex) {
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
                  if (i >= shown.length) {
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
                  return switch (shown[i]) {
                    DidlContainer c => ContainerTile(
                        container: c,
                        placeholder: c.isPlaylist ? Icons.queue_music : Icons.folder,
                        onMore: () => showQueueActions(context,
                            title: c.title,
                            playlist: c,
                            playlistActions: serverPlaylistMenu(context, widget.server, c),
                            tracks: () => widget.server.contentDirectory.collectTracks(c.id)),
                        onTap: () => _openContainer(c, Scrollable.of(context)),
                      ),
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
                        onTap: () => AppServices.instance.playFromHereOnTap.value ? _playFromHere(item) : _start([item]),
                        onMore: () => showQueueActions(context,
                            title: item.title,
                            track: item,
                            playNowLabel: 'Play',
                            playNow: () => _start([item]),
                            fromHere: item.isAudio ? () => _from(item) : null,
                            playFromHere: item.isAudio ? () => _playFromHere(item) : null,
                            info: () => showTrackInfo(context, item),
                            tracks: () async => [item],
                            audio: item.isAudio),
                      ),
                  };
                },
              ),
            )),
      bottomNavigationBar: const MiniPlayer(),
    );
  }
}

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
  if (player.pendingRenderer.value?.udn == out.id) {
    if (context.mounted) {
      messenger.showSnackBar(SnackBar(content: Text('Waiting for ${out.name}. Playback stays on ${player.output.name}.')));
    }
    return;
  }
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

  const _SearchButton({required this.server});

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
                onPressed: () => Navigator.push(context,
                    MaterialPageRoute<void>(builder: (_) => SearchPage(server: widget.server))),
              ),
      );
}

class ContainerTile extends StatelessWidget {
  final DidlContainer container;
  final VoidCallback onTap;
  final VoidCallback onMore;

  /// Shown when the container has no artwork.
  final IconData placeholder;

  const ContainerTile(
      {super.key, required this.container, required this.onTap, required this.onMore, this.placeholder = Icons.folder});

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
        IconButton(tooltip: 'More', icon: const Icon(Icons.more_vert), onPressed: onMore),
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
    final theme = Theme.of(context);
    final choice = playlistChoice;
    // Title only by default: listeners asked to fit more tracks on a phone screen.
    final details = trackDetails.enabled.value && item.isAudio ? item.trackSubtitle(trackDetails.selected) : '';
    final tile = ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      // Tint only the background so track details retain their normal contrast.
      tileColor: choice?.checked == true
          ? theme.colorScheme.primary.withValues(alpha: 0.14)
          : playing ? theme.colorScheme.primary.withValues(alpha: 0.08) : null,
      minLeadingWidth: 0,
      horizontalTitleGap: 8,
      leading: Row(mainAxisSize: MainAxisSize.min, children: [
        if (showArtwork && item.isAudio)
          Stack(children: [
            CoverArt(item.albumArt, size: 32),
            if (playing) const Positioned.fill(child: PlayingBars()),
          ]),
        SizedBox(
          width: 24,
          child: Text(
            item.trackNumber?.toString() ?? '',
            textAlign: TextAlign.right,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      ]),
      title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis,
          style: playing ? TextStyle(color: theme.colorScheme.primary, fontWeight: FontWeight.w600) : null),
      subtitle: details.isEmpty
          ? null
          : Text(details, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        if (playing && !showArtwork)
          const Padding(padding: EdgeInsets.only(right: 8), child: SizedBox.square(dimension: 24, child: PlayingBars())),
        Text(formatDuration(item.duration), style: theme.textTheme.bodySmall),
        if (choice != null)
          Checkbox(value: choice.checked, onChanged: choice.toggle == null ? null : (_) => choice.toggle!())
        else IconButton(
          tooltip: 'More',
          icon: const Icon(Icons.more_vert),
          visualDensity: VisualDensity.compact,
          onPressed: onMore,
        ),
      ]),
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
