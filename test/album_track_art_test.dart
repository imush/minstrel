import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/car/car_library.dart';
import 'package:minstrel/homes.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/pages/now_playing_page.dart';
import 'package:minstrel/pages/offline_page.dart';
import 'package:minstrel/pages/search_page.dart';
import 'package:minstrel/pages/servers_page.dart';
import 'package:minstrel/pages/settings_page.dart';
import 'package:minstrel/playback/relay.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel/widgets/mini_player.dart';
import 'package:minstrel/widgets/playing_track.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher_platform_interface/method_channel_url_launcher.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'library_fixtures.dart';

class _Directory extends Fake implements ContentDirectory {
  int? pageSize;
  int? failAt;
  Completer<void>? secondPage;
  final starts = <int>[];
  final tracks = didl([
    track('one', 'First'),
    track('two', 'Second'),
    '<item id="three" parentID="album"><dc:title>Third</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '<upnp:originalTrackNumber>3</upnp:originalTrackNumber></item>',
    track('film', 'Film', cls: 'object.item.videoItem.movie'),
  ]);
  final root = didl([
    container('album', 'The album', cls: 'object.container'),
    track('loose', 'Loose track'),
  ]);

  @override
  Future<BrowseResult> browse(String objectId,
          {int start = 0, int count = 200, String filter = '*', String sort = ''}) async {
    starts.add(start);
    if (start == 100 && secondPage != null) await secondPage!.future;
    if (start == failAt) throw StateError('Page unavailable');
    return browsePage(objectId == '0' ? root : tracks, start, pageSize ?? count);
  }

  bool searchable = false;
  @override
  Future<Set<String>> playlistActions() async => {ContentDirectory.createReferenceAction};
  @override
  Future<String> searchCapabilities() async => searchable ? 'dc:title' : '';
  @override
  Future<String?> containerShortcut(String name) async => null;
  @override
  Future<BrowseResult> search(String containerId, String criteria, {int start = 0, int count = 200}) async =>
      browsePage(tracks, start, count);
}

class _Player extends LibraryTestPlayer {
  @override
  QualityPreference get preference => QualityPreference.best;

  final requests = <(List<String>, int)>[];
  final transport = <String>[];
  (int, int)? moved;
  int? removed;
  Duration? sought;
  bool failSeek = false;

  @override
  Future<void> seek(Duration position) async {
    sought = position;
    if (failSeek) throw StateError('Seek unavailable');
  }

  @override
  Future<void> skipToPrevious() async => transport.add('previous');
  @override
  Future<void> skipToNext() async => transport.add('next');
  @override
  Future<void> play() async => transport.add('play');
  @override
  Future<void> pause() async => transport.add('pause');

  @override
  Future<void> moveQueueItem(int from, int to) async {
    moved = (from, to);
  }

  @override
  Future<void> removeQueueItemAt(int index) async {
    removed = index;
    loadTracks((entries.toList()..removeAt(index)).map((e) => e.item));
  }

  @override
  Future<void> skipToQueueItem(int index) async => report(index);

  void pauseAt(int index) {
    report(index, playing: false);
    mediaItem.add(queue.value[index]);
  }

  @override
  List<DidlItem> get needRelay => const [];
  @override
  List<DidlItem> get skipped => const [];
  @override
  Future<void> playItems(List<DidlItem> items, int start) async {
    requests.add(([for (final item in items) item.title], start));
  }
}

class _Speaker extends Fake implements MediaRenderer {
  @override
  final name = 'WiiM Ultra for Stereo in the living room';
  int? level = 15;
  final writes = <int>[];

  @override
  Future<int?> volume() async => level;
  @override
  Future<void> setVolume(int v) async {
    writes.add(v);
    level = v;
  }
  @override
  Future<VolumeRange?> volumeRange() async => (min: 0, max: 100);
  @override
  String get udn => 'uuid:speaker';
  @override
  int? get volumeUnity => null;
}

class _Car extends Fake implements CarLibrary {
  @override
  Future<void> remember(String udn, String containerId, String title, Uri? art) async {}
}

class _Registry extends Fake implements DeviceRegistry {
  @override
  final servers = <MediaServer>[];
  @override
  List<MediaRenderer> get renderers => const [];
  @override
  Stream<void> get changes => const Stream.empty();
}

class _Routes extends HomeProxy {
  final routes = <String, HomeStatus>{};

  @override
  HomeStatus status(String id) => routes[id] ?? super.status(id);
}

class _Homes extends Fake with ChangeNotifier implements Homes {
  @override
  List<Home> get homes => const [];
  @override
  final _Routes proxy = _Routes();
  @override
  Future<List<SpeakerRooms>> speakerRooms() async => const [];

  void setRoute(String id, HomeStatus status) {
    proxy.routes[id] = status;
    notifyListeners();
  }
}

class _Cache extends CacheStore {
  _Cache() : super(Directory.systemTemp);

  @override
  final entries = <CacheEntry>[];
}

class _GuideLauncher extends MethodChannelUrlLauncher {
  final calls = <(String, PreferredLaunchMode)>[];
  bool available = true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    calls.add((url, options.mode));
    return available;
  }
}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final registry = _Registry();
  @override
  final _Homes homes = _Homes();
  @override
  late final relay = Relay(homes.proxy);
  @override
  String? get compression => homes.proxy.compression;
  @override
  bool get offersDemo => false;
  @override
  List<String> get manualDevices => const [];
  @override
  final cache = _Cache()..enabled = false;
  @override
  late final cacheFetcher = CacheFetcher(cache, homes.proxy);
  @override
  final _Player player = _Player();
  @override
  final LibraryTestRecovery rendererRecovery = LibraryTestRecovery();
  @override
  final car = _Car();
  @override
  final SharedPreferences prefs;

  _Services(this.prefs);
}

void main() {
  late _Services services;
  late _Directory directory;
  late MediaServer server;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    services = _Services(await SharedPreferences.getInstance());
    AppServices.instance = services;
    addTearDown(services.player.dispose);
    addTearDown(services.homes.dispose);
    addTearDown(services.relay.dispose);
    addTearDown(services.cache.dispose);
    addTearDown(services.cacheFetcher.proxy.close);
    addTearDown(services.cacheFetcher.dispose);
  });
  setUp(() {
    services.player.requests.clear();
    final device = UpnpDevice.parseAll(
        '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
        '<UDN>uuid:server</UDN><friendlyName>Library</friendlyName></device></root>',
        Uri.parse('http://server/description.xml')).single;
    directory = _Directory();
    server = MediaServer(device, directory);
  });

  Future<void> browse(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: server.name)));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  Future<void> enableFromHere({bool wrap = false}) async {
    await services.playFromHereOnTap.setEnabled(true);
    await services.playFromHereEverywhere.setEnabled(true);
    await services.playFromHereWraps.setEnabled(wrap);
    addTearDown(() async {
      await services.playFromHereOnTap.setEnabled(false);
      await services.playFromHereEverywhere.setEnabled(false);
      await services.playFromHereWraps.setEnabled(false);
    });
  }

  testWidgets('waiting is quiet and a retry allows browsing and Cancel with an empty queue', (tester) async {
    tester.platformDispatcher.localeTestValue = const Locale('de');
    addTearDown(tester.platformDispatcher.clearLocaleTestValue);
    final recovery = services.rendererRecovery;
    final before = recovery.disconnects;
    recovery.waiting.value = 'WiiM Ultra';
    await browse(tester);
    expect(find.byTooltip('Waiting for WiiM Ultra'), findsOneWidget);
    expect(find.text('Cancel'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);

    recovery.waiting.value = null;
    recovery.notice.value = 'WiiM Ultra';
    await tester.pumpAndSettle();
    expect(find.text('Connecting to WiiM Ultra'), findsOneWidget);
    expect(find.byTooltip('Play on: This device'), findsOneWidget);
    await tap(tester, 'The album');
    expect(find.text('First'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    recovery.notice.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsNothing);
    expect(find.text('First'), findsOneWidget);
    expect(recovery.disconnects, before);

    recovery.notice.value = 'WiiM Ultra';
    await tester.pumpAndSettle();
    await tap(tester, 'Cancel');
    expect(recovery.disconnects, before + 1);
    expect(find.text('Cancel'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('direct tap follows the saved preference and explicit Play still plays one', (tester) async {
    await browse(tester);
    await tap(tester, 'The album');
    final requests = services.player.requests;
    expect(services.playFromHereOnTap.value, isFalse);
    await tap(tester, 'Second');
    expect(requests.single.$1, ['Second']);
    await enableFromHere();
    await services.prefs.reload();
    expect(services.prefs.getBool('playFromHereOnTap'), isTrue);
    await tap(tester, 'Second');
    expect(requests.last.$1, ['First', 'Second', 'Third']);
    await tester.longPress(find.text('Second'));
    await tester.pumpAndSettle();
    await tap(tester, 'Play');
    expect(requests.last.$1, ['Second']);
    await tester.longPress(find.text('Second'));
    await tester.pumpAndSettle();
    await tap(tester, 'Play from here');
    expect(requests.last.$1, ['Second', 'Third']);
    await tap(tester, 'Third');
    expect(requests.last.$1, ['First', 'Second', 'Third']);
    expect(requests.map((r) => r.$2), [0, 1, 0, 0, 2]);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('a tap plays one track on the phone while the option covers the car only', (tester) async {
    await browse(tester);
    await tap(tester, 'The album');
    final requests = services.player.requests;
    await services.playFromHereOnTap.setEnabled(true);
    addTearDown(() => services.playFromHereOnTap.setEnabled(false));
    expect(services.playFromHereEverywhere.value, isFalse);
    await tap(tester, 'Second');
    expect(requests.last.$1, ['Second']);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('wrapping plays the whole list once, starting at the tapped track', (tester) async {
    await browse(tester);
    await tap(tester, 'The album');
    final requests = services.player.requests;
    await enableFromHere(wrap: true);
    await tap(tester, 'Second');
    expect(requests.last.$1, ['Second', 'Third', 'First']);
    expect(requests.last.$2, 0);
    await tap(tester, 'First');
    expect(requests.last.$1, ['First', 'Second', 'Third']);
    await tester.longPress(find.text('Second'));
    await tester.pumpAndSettle();
    await tap(tester, 'Play from here');
    expect(requests.last.$1, ['Second', 'Third'], reason: 'the explicit action never wraps');
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  for (final fail in [false, true]) {
    testWidgets('playlist tap keeps every page and the right occurrence (page error: $fail)', (tester) async {
      await enableFromHere();
      directory.root.addAll(didl([container('mix', 'Mix', cls: DidlContainer.playlistClass)]));
      directory.pageSize = 50;
      if (fail) directory.failAt = 50;
      directory.tracks
        ..clear()
        ..addAll(didl([
          track('same', 'Repeated'), track('skip', 'Earlier'), track('same', 'Repeated'),
          for (var i = 3; i < 108; i++) track('$i', 'Song $i'),
        ]));
      await browse(tester);
      await tap(tester, 'Mix');
      expect(directory.starts, [0, 0]);
      await tester.tap(find.text('Repeated').last);
      await tester.pumpAndSettle();
      final requests = services.player.requests;
      if (fail) {
        expect(requests, isEmpty);
        expect(find.text('Could not load all remaining tracks. Please try again.'), findsOneWidget);
      } else {
        expect(directory.starts, [0, 0, 50, 100]);
        expect(requests.single.$1, directory.tracks.map((t) => t.title));
        expect(requests.single.$2, 2);
      }
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('Play all waits for a playlist edit during paging or a refresh', (tester) async {
    directory.root
      ..clear()
      ..addAll(didl([for (var i = 0; i < 103; i++) track('song-$i', 'Song $i')]));
    await browse(tester);
    final requests = services.player.requests;
    final play = find.byTooltip('Play all');
    directory.secondPage = Completer<void>();
    await tester.tap(play);
    await tester.pump();
    expect(directory.starts, [0, 100]);
    directory.root.removeAt(0);
    server.playlistChanged('0', 'edited');
    await tester.pump();
    directory.secondPage!.complete();
    await tester.pumpAndSettle();
    expect(directory.starts, [0, 100, 0, 100]);
    expect(requests.single.$1.first, 'Song 1');

    // Even a previously complete page must wait for the replacement rows.
    directory.secondPage = Completer<void>();
    directory.root.removeAt(0);
    server.playlistChanged('0', 'edited');
    await tester.pump();
    await tester.tap(play);
    await tester.pump();
    expect(requests, hasLength(1));
    directory.secondPage!.complete();
    await tester.pumpAndSettle();
    expect(requests.last.$1.first, 'Song 2');
    expect(directory.starts, [0, 100, 0, 100, 0, 100]);
  });

  testWidgets('All tracks queues only the filtered audio in display order', (tester) async {
    await enableFromHere();
    directory.root
      ..clear()
      ..addAll(didl([
        container('folder', 'Song folder'),
        track('first', 'Song Z'),
        track('movie', 'Song video', cls: 'object.item.videoItem.movie'),
        track('other', 'Other'),
        track('middle', 'Song B'),
        for (var i = 0; i < 110; i++) track('skip$i', 'Skip $i'),
        track('last', 'Song A'),
      ]));
    await browse(tester);
    await tester.tap(find.byTooltip('Filter'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Song');
    await tester.pumpAndSettle();
    await tap(tester, 'Song B');
    final request = services.player.requests.single;
    expect(request.$1, ['Song Z', 'Song B', 'Song A']);
    expect(request.$2, 1);
    expect(directory.starts, [0, 100]);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('album details are optional without changing server titles, covers or folders', (tester) async {
    const title = 'Artist - Record';
    const tags = '<upnp:artist>Artist</upnp:artist><dc:date>1997-01-01</dc:date>';
    directory.root
      ..clear()
      ..addAll(didl([
        container('album', title, tags: tags),
        container('other', 'Other album', tags: tags),
        container('folder', 'Folder', cls: DidlContainer.folderClass, tags: tags),
      ]));
    await browse(tester);
    final album = find.widgetWithText(ContainerTile, title);
    final folder = find.widgetWithText(ContainerTile, 'Folder');
    final art = find.descendant(of: album, matching: find.byType(CoverArt));
    final more = find.descendant(of: album, matching: find.byType(IconButton));
    final nextArt = find.descendant(of: find.widgetWithText(ContainerTile, 'Other album'), matching: find.byType(CoverArt));
    final details = find.text('Artist · 1997');
    expect(details, findsNWidgets(3));
    final height = tester.getSize(album).height;
    expect(height, lessThan(tester.getSize(folder).height));
    void checkLayout({required double gap}) {
      expect(tester.getSize(art), const Size.square(48));
      expect(tester.getTopLeft(nextArt).dy - tester.getBottomLeft(art).dy, gap);
      expect(tester.getTopLeft(find.text(title)).dx - tester.getTopRight(art).dx, 12);
      expect(tester.getSize(more).height, greaterThanOrEqualTo(48));
    }

    checkLayout(gap: 16);

    addTearDown(() => services.albumDetails.setEnabled(true));
    await services.albumDetails.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.descendant(of: folder, matching: details), findsOneWidget);
    expect(details, findsOneWidget);
    expect(tester.getSize(album).height, lessThan(height));
    checkLayout(gap: 12);
    await services.prefs.reload();
    expect(services.prefs.getBool('showAlbumDetails'), isFalse);
    await services.albumDetails.setEnabled(true);
    await tester.pumpAndSettle();
    expect(details, findsNWidgets(3));
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  // A page transition can move the entire list without changing its offset.
  Rect rowBounds(WidgetTester tester, ScrollableState list, Finder row) {
    final child = find.descendant(of: find.byWidget(list.widget), matching: row);
    return tester.getRect(child);
  }

  for (final back in ['button', 'breadcrumb', 'swipe']) {
    testWidgets('the first frame back already shows the same album beyond page one ($back)', (tester) async {
      directory.root
        ..clear()
        ..addAll(didl([for (var i = 0; i < 160; i++) container('album-$i', 'Album $i')]));
      await browse(tester);
      final album = find.text('Album 123');
      await tester.scrollUntilVisible(album, 450);
      await tester.pumpAndSettle();
      final list = Scrollable.of(tester.element(album));
      final offset = list.position.pixels;
      final bounds = rowBounds(tester, list, album);
      expect(offset, greaterThan(0));
      expect(directory.starts, [0, 100]);
      await tap(tester, 'Album 123');
      expect(find.text('First'), findsOneWidget);
      expect(Scrollable.of(tester.element(find.text('First'))).position.pixels, 0);
      // Simulate the covered list losing its position while the album is open.
      list.position.jumpTo(0);
      await tester.pump();
      void checkFrame() {
        expect(list.position.pixels, closeTo(offset, 0.1));
        expect(list.mounted, isTrue);
        expect(rowBounds(tester, list, album), rectMoreOrLessEquals(bounds, epsilon: 0.1));
      }

      if (back == 'breadcrumb') {
        directory.secondPage = Completer<void>();
        server.playlistChanged('0', 'new-playlist');
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Go back to'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(server.name));
      } else if (back == 'swipe') {
        final track = find.text('First');
        final foreground = tester.getRect(track);
        final gesture = await tester.startGesture(const Offset(1, 200));
        await gesture.moveBy(const Offset(40, 0));
        await gesture.moveBy(const Offset(430, 0));
        await tester.pump();
        checkFrame();
        expect(tester.getRect(track), foreground);
        await tester.pump();
        expect(tester.getRect(track).left, greaterThan(foreground.left));
        checkFrame();
        await gesture.up();
      } else {
        await tester.pageBack();
      }
      await tester.pump();
      checkFrame();
      await tester.pump(const Duration(milliseconds: 32));
      checkFrame();
      directory.secondPage?.complete();
      await tester.pumpAndSettle();
      checkFrame();
      expect(directory.starts, back == 'breadcrumb' ? [0, 100, 0, 0, 100] : [0, 100, 0]);
    }, variant: back == 'swipe' ? const TargetPlatformVariant({TargetPlatform.iOS})
        : const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('an open folder refreshes after a playlist write on the same server', (tester) async {
    await browse(tester);
    directory.root.addAll(didl([container('mix', 'New mix', cls: DidlContainer.playlistClass)]));
    MediaServer(server.device, directory, homeId: 'other-home').playlistChanged('0', 'mix');
    server.playlistChanged('unrelated-folder', 'mix');
    await tester.pumpAndSettle();
    expect(find.text('New mix'), findsNothing);
    MediaServer(server.device, directory).playlistChanged('0', 'mix');
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('New mix'), findsOneWidget);
  });

  testWidgets('playlist rows match a unique sibling URL across short pages', (tester) async {
    String entry(String id, String title, String source, {bool folder = false, String parent = '0'}) {
      final tag = folder ? 'container' : 'item';
      final type = folder ? DidlContainer.playlistClass : 'object.item.playlistItem';
      return '<$tag id="$id" parentID="$parent"><dc:title>$title</dc:title><upnp:class>$type</upnp:class>'
          '<res protocolInfo="http-get:*:audio/x-mpegurl:*" size="53">http://music/$source/file.m3u8</res></$tag>';
    }
    directory.pageSize = 2;
    directory.root
      ..clear()
      ..addAll(didl([
        entry('1', 'Kür…', 'a'),
        entry('2', 'Other parent', 'a', parent: '9'),
        entry('3', 'Kürzlich. gehört', 'a', folder: true),
        entry('4', 'Separate file', 'b'),
        entry('5', 'Two sources', 'c', folder: true),
        entry('6', 'Copy 1', 'c'),
        entry('7', 'Copy 2', 'c'),
      ]));
    await browse(tester);
    expect(directory.starts, [0, 2, 4, 6]);
    expect(find.text('Kür…'), findsNothing);
    for (final title in ['Kürzlich. gehört', 'Other parent', 'Separate file', 'Two sources', 'Copy 1', 'Copy 2']) {
      expect(find.text(title), findsOneWidget);
    }
    await tester.longPress(find.text('Kürzlich. gehört'));
    await tester.pumpAndSettle();
    expect(find.text('Save a copy…'), findsOneWidget);
    expect(find.text('Play now'), findsOneWidget);
    expect(find.text('Edit playlist'), findsNothing);
    expect(find.text('Delete playlist'), findsNothing);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.widgetWithText(ItemTile, 'Separate file'), matching: find.byTooltip('More')));
    await tester.pumpAndSettle();
    expect(find.text('Save a copy…'), findsOneWidget);
    expect(find.text('Play now'), findsNothing);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();
    await tap(tester, 'Kürzlich. gehört');
    expect(find.text('First'), findsOneWidget);
  });

  void queueItem(MediaItem item) {
    final player = services.player;
    player.mediaItem.add(item);
    player.report(0, playing: false);
    addTearDown(() {
      player.mediaItem.add(null);
      player.playbackState.add(PlaybackState());
      player.positions.add(Duration.zero);
      player.sought = null;
      player.failSeek = false;
      player.transport.clear();
    });
  }

  void queueTracks(Iterable<DidlItem> tracks) {
    final player = services.player;
    player.loadTracks(tracks);
    addTearDown(() => player.loadTracks(const []));
    queueItem(player.queue.value.first);
  }

  Future<void> showMiniPlayer(WidgetTester tester, MediaItem item) async {
    queueItem(item);
    await tester.pumpWidget(const MaterialApp(home: Scaffold(bottomNavigationBar: MiniPlayer())));
    // The position stream is subscribed after the media item arrives.
    // A scrolling line keeps animating, so do not wait for it to settle.
    await tester.pump();
    await tester.pump();
  }

  Future<void> startBackTransition(WidgetTester tester) async {
    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> showSongs(WidgetTester tester, String view, int count) async {
    final songs = [for (var i = 1; i <= count; i++) track('song-$i', 'Song $i')];
    final tracks = didl(songs).cast<DidlItem>();
    if (view == 'on this device') {
      addTearDown(services.cache.entries.clear);
      for (final (index, item) in tracks.indexed) {
        services.cache.entries.add(CacheEntry(
          key: item.id, file: item.id, bytes: 1, resource: item.resources.first,
          didl: wrapDidlLite(songs[index]), lastPlayed: DateTime.utc(2026),
        ));
      }
      await tester.pumpWidget(const MaterialApp(home: OfflinePage()));
      await tester.pumpAndSettle();
      await tap(tester, 'Album');
    } else {
      directory.tracks.addAll(tracks);
      if (view == 'search') {
        directory.searchable = true;
        await tester.pumpWidget(MaterialApp(home: SearchPage(server: server)));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Song');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pumpAndSettle();
      } else {
        if (view == 'playlist') {
          directory.root.addAll(didl([container('mix', 'Mix', cls: DidlContainer.playlistClass)]));
        }
        await browse(tester);
        await tap(tester, view == 'playlist' ? 'Mix' : 'The album');
      }
    }
  }

  for (final view in ['search', 'on this device']) {
    testWidgets('a tap in $view keeps earlier tracks only when enabled', (tester) async {
      await showSongs(tester, view, 3);
      final requests = services.player.requests;
      await tap(tester, 'Song 2');
      expect(requests.single.$1, ['Song 2']);
      expect(requests.single.$2, 0);
      await enableFromHere();
      await tap(tester, 'Song 2');
      // Search results are a mix, not an album: a found track plays alone.
      expect(requests.last.$1, view == 'search' ? ['Song 2'] : ['Song 1', 'Song 2', 'Song 3']);
      expect(requests.last.$2, view == 'search' ? 0 : 1);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('Settings opens the guide at Settings and offers the address if opening fails', (tester) async {
    const url = 'https://minstrelplayer.org/app#settings';
    final original = UrlLauncherPlatform.instance;
    addTearDown(() => UrlLauncherPlatform.instance = original);
    final launcher = _GuideLauncher();
    UrlLauncherPlatform.instance = launcher;
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    final help = find.byTooltip('User guide');
    expect(launcher.calls, isEmpty);
    await tester.tap(help);
    await tester.pumpAndSettle();
    expect(launcher.calls.single, (url, PreferredLaunchMode.externalApplication));
    expect(find.byType(AlertDialog), findsNothing);

    launcher.available = false;
    await tester.tap(help);
    await tester.pumpAndSettle();
    expect(tester.widget<SelectableText>(find.byType(SelectableText)).data, url);
    await tap(tester, 'Close');
    expect(help, findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  for (final action in ['defaults', 'change', 'dismiss']) {
    testWidgets('welcome waits for the phone and remembers the choices ($action)', (tester) async {
      services.registry.servers.add(server);
      addTearDown(services.registry.servers.clear);
      await services.prefs.setBool('mobilePlaybackDefaults', true);
      await services.trackDetails.enabled.setEnabled(true);
      addTearDown(() async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await services.trackDetails.setClassicalCredits(false);
        await services.trackDetails.enabled.setEnabled(false);
        await services.trackArtwork.setEnabled(false);
        await services.shuffleAndRepeat.setEnabled(false);
        await services.preloadCellular.setEnabled(false);
        await services.prefs.remove('preloadCellular');
        await services.prefs.remove('mobilePlaybackDefaults');
      });
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(320, 568));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpWidget(const MaterialApp(home: ServersPage()));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('What do you mostly listen to?'), findsOneWidget);
      expect(find.text('Which networks should Minstrel use to preload music?'), findsOneWidget);
      expect(find.textContaining('when you lose signal'), findsOneWidget);
      for (final label in ['Popular', 'Wi-Fi only']) {
        expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label)).selected, isTrue);
      }
      if (action != 'defaults') {
        await tap(tester, 'Classical');
        await tester.ensureVisible(find.text('Wi-Fi and cellular'));
        await tap(tester, 'Wi-Fi and cellular');
      }
      expect(services.preloadCellular.value, isFalse);
      if (action == 'dismiss') {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      } else {
        await tap(tester, 'Continue');
      }
      final changed = action == 'change';
      expect(services.preloadCellular.value, changed);
      expect(services.preloadTracks, 3);
      expect(services.trackArtwork.value, !changed);
      expect(services.shuffleAndRepeat.value, !changed);
      final song = track('song', 'Song').replaceFirst(
          '<upnp:album>', '<upnp:artist role="Composer">Berg</upnp:artist><upnp:album>');
      expect(services.trackDetails.subtitleFor(didl([song]).single as DidlItem),
          changed ? 'Berg · Walter' : 'Walter · Album');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(const MaterialApp(home: ServersPage()));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  for (final view in ['album', 'playlist', 'search', 'servers', 'on this device']) {
    Future<void> checkReturn(WidgetTester tester, String destination) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      queueTracks(directory.tracks.whereType<DidlItem>().take(2));
      if (view == 'servers') {
        services.registry.servers.addAll(List.filled(25, server));
        addTearDown(services.registry.servers.clear);
        await tester.pumpWidget(const MaterialApp(home: ServersPage()));
        await tester.pumpAndSettle();
      } else {
        await showSongs(tester, view, 25);
      }
      final last = find.text(view == 'servers' ? 'Play on' : 'Song 25');
      final scroll = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(last, 350, scrollable: scroll);
      await tester.pumpAndSettle();
      final list = Scrollable.of(tester.element(last));
      final offset = list.position.pixels;
      final bounds = rowBounds(tester, list, last);
      expect(offset, greaterThan(0));

      final queue = destination == 'Queue';
      await tester.tap(find.descendant(of: find.byType(MiniPlayer), matching: find.text(queue ? 'Queue' : 'First')));
      await tester.pump();
      // A taller viewport during the transition shortens the list's scroll range.
      await tester.binding.setSurfaceSize(const Size(800, 900));
      await tester.pumpAndSettle();
      expect(queue ? find.byTooltip('Clear queue') : find.byType(NowPlayingPage), findsOneWidget);
      expect(list.position.pixels, lessThan(offset));
      services.player.pauseAt(1);
      await tester.pumpAndSettle();
      expect(find.text('Second'), findsOneWidget);
      if (queue) {
        expect(find.descendant(of: find.widgetWithText(TrackTile, 'Second'), matching: find.byType(PlayingBars)),
            findsOneWidget);
      }
      await tester.binding.setSurfaceSize(null);
      list.position.jumpTo(0);
      await tester.pump();
      // The list behind the player may still be laying out after the resize.
      await tester.tap(find.byType(BackButton).hitTestable());
      for (final delay in [Duration.zero, const Duration(milliseconds: 32), const Duration(milliseconds: 100)]) {
        await tester.pump(delay);
        expect(list.position.pixels, closeTo(offset, 0.1));
        expect(rowBounds(tester, list, last), rectMoreOrLessEquals(bounds, epsilon: 0.1));
      }
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(MiniPlayer), matching: find.text(queue ? 'Queue' : 'Second')));
      await tester.pump();
      await tester.binding.setSurfaceSize(const Size(800, 900));
      await tester.pumpAndSettle();
      // The old viewport can still be in use when the pop starts.
      await startBackTransition(tester);
      await tester.binding.setSurfaceSize(null);
      await tester.pumpAndSettle();
      expect(list.position.pixels, closeTo(offset, 0.1));
      expect(Scrollable.of(tester.element(last)), same(list));
      expect(rowBounds(tester, list, last), rectMoreOrLessEquals(bounds, epsilon: 0.1));
      expect(directory.starts, view == 'album' || view == 'playlist' ? [0, 0] : isEmpty);
    }

    for (final destination in ['Now Playing', 'Queue']) {
      testWidgets('returning from $destination restores $view after a resize and track change',
          (tester) => checkReturn(tester, destination),
          variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
    }
  }

  for (final (before, after) in const [
    (Size(1194, 834), Size(540, 600)),
    (Size(1194, 834), Size(834, 1194)),
    (Size(390, 844), Size(844, 390)),
  ]) {
    testWidgets('the list is ready before revealing a resized window ($before to $after)', (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(before);
      queueTracks(directory.tracks.whereType<DidlItem>().take(2));
      await showSongs(tester, 'album', 50);
      final title = after.height > before.height ? 'Song 50' : 'Song 20';
      final row = find.text(title);
      await tester.scrollUntilVisible(row, 350, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      final list = Scrollable.of(tester.element(row));
      final offset = list.position.pixels;
      expect(offset, greaterThan(0));
      await tester.tap(find.descendant(of: find.byType(MiniPlayer), matching: find.text('First')));
      await tester.pumpAndSettle();
      final oldViewport = list.position.viewportDimension;
      await tester.binding.setSurfaceSize(after);
      await tester.pumpAndSettle();
      // Check the hidden list before any pop or transition has begun.
      expect(find.byType(NowPlayingPage), findsOneWidget);
      expect(row, findsNothing);
      expect(list.position.viewportDimension, isNot(oldViewport));
      final ready = list.position.pixels;
      expect(ready, closeTo(offset.clamp(0, list.position.maxScrollExtent), 0.1));
      final bounds = tester.getRect(find.text(title, skipOffstage: false));
      expect(bounds.overlaps(Offset.zero & after), isTrue);
      await tester.pageBack();
      await tester.pump();
      expect(rowBounds(tester, list, row), rectMoreOrLessEquals(bounds, epsilon: 0.1));
      expect(list.position.pixels, closeTo(ready, 0.1));
      for (final ms in [16, 100, 400]) {
        await tester.pump(Duration(milliseconds: ms));
        expect(rowBounds(tester, list, row), rectMoreOrLessEquals(bounds, epsilon: 0.1));
      }
      await tester.pumpAndSettle();
      expect(rowBounds(tester, list, row), rectMoreOrLessEquals(bounds, epsilon: 0.1));
      expect(directory.starts, [0, 0]);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('returning from Queue via Now Playing keeps a short album in place across a mini player gap', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1194, 834));
    for (final pref in [services.serverPlaylists, services.trackArtwork, services.trackDetails.enabled]) {
      final previous = pref.value;
      addTearDown(() => pref.setEnabled(previous));
      await pref.setEnabled(true);
    }
    directory.tracks
      ..clear()
      ..addAll(didl([for (var i = 1; i <= 9; i++) track('$i', 'Song $i')], serverUdn: server.udn));
    final player = services.player;
    queueTracks(directory.tracks.cast<DidlItem>());
    await browse(tester);
    await tap(tester, 'The album');
    expect(find.text('Select tracks'), findsOneWidget);
    final list = Scrollable.of(tester.element(find.text('Song 9')));
    await tester.drag(find.byType(ListView), const Offset(0, -180));
    await tester.pumpAndSettle();
    final offset = list.position.pixels;
    expect(offset, greaterThan(0));
    final lastTile = find.widgetWithText(TrackTile, 'Song 9');
    final height = tester.getSize(lastTile).height;
    await tester.tap(find.descendant(of: find.byType(MiniPlayer), matching: find.text('Song 1')));
    await tester.pumpAndSettle();
    final controls = find.byType(PlaybackControls);
    final bounds = tester.getRect(controls);
    await tester.tap(find.byTooltip('Queue'));
    await tester.pumpAndSettle();
    expect(tester.getSize(lastTile).height, height);
    await startBackTransition(tester);
    expect(tester.getRect(controls), rectMoreOrLessEquals(bounds, epsilon: 0.1));
    await tester.pumpAndSettle();
    await startBackTransition(tester);
    player.mediaItem.add(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(list.position.pixels, 0);
    player.pauseAt(1);
    await tester.pumpAndSettle();
    expect(list.position.pixels, closeTo(offset, 0.1));
    expect(directory.starts, [0, 0]);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('compact mini player uses one row and reacts to a saved size change', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const item = MediaItem(id: '1', title: 'First', artist: 'Artist', album: 'Album');
    await showMiniPlayer(tester, item);
    final bar = find.byType(MiniPlayer);
    final size = services.largerMiniPlayer(tester.element(bar));
    final previous = size.value;
    addTearDown(() => size.setEnabled(previous));
    await size.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.text('Queue'), findsNothing);
    await tester.binding.setSurfaceSize(const Size(320, 568));
    await tester.pump();
    final height = tester.getSize(bar).height;
    expect(height, lessThanOrEqualTo(64));
    expect(tester.getCenter(find.byIcon(Icons.play_arrow)).dy, tester.getCenter(bar).dy);
    expect(find.text('Artist · This device'), findsOneWidget);
    expect(find.text('Album'), findsNothing);
    expect(find.byTooltip('Previous track'), findsOneWidget);
    expect(find.byTooltip('Next track'), findsOneWidget);
    await size.setEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.getSize(bar).height, greaterThan(height));
    expect(find.text('Album'), findsOneWidget);
    expect(find.text('This device'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  for (final artwork in [false, true]) {
    testWidgets('mini player centers the track and controls above the gesture area (artwork: $artwork)', (tester) async {
      final view = tester.view;
      addTearDown(view.reset);
      view.devicePixelRatio = 2;
      view.physicalSize = const Size(2388, 1668);
      view.padding = view.viewPadding = const FakeViewPadding(bottom: 40);
      final art = artwork ? directory.tracks.first.albumArt! : null;
      await showMiniPlayer(tester, MediaItem(
        id: '1', title: 'First', artist: 'Artist', album: 'Album', artUri: art, duration: const Duration(minutes: 7),
      ));

      final surface = find.descendant(of: find.byType(MiniPlayer), matching: find.byType(Material)).first;
      final content = tester.getRect(find.byKey(const ValueKey('mini-player')));
      expect(tester.getRect(surface).bottom, view.physicalSize.height / view.devicePixelRatio);
      expect(content.bottom, (view.physicalSize.height - view.padding.bottom) / view.devicePixelRatio);
      expect(content.height, lessThanOrEqualTo(56));
      expect(tester.widget<CoverArt>(find.byType(CoverArt)).uri, art);
      expect(tester.getTopLeft(find.text('First')).dy - content.top,
          closeTo(content.bottom - tester.getBottomLeft(find.text('Album')).dy, 0.1));
      for (final control in [
        find.byType(CoverArt),
        find.byIcon(Icons.skip_previous),
        find.byIcon(Icons.play_arrow),
        find.byIcon(Icons.skip_next),
        find.byType(Slider),
        find.byTooltip('Play on: This device'),
        find.byType(QueueButton),
      ]) {
        expect(tester.getCenter(control).dy, closeTo(content.center.dy, 0.1), reason: control.toString());
      }
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('mini player keeps album, credits and output visible at different widths', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1194, 834));
    const credits = 'Composer · Artist';
    const album = 'A long album title that needs the full width of a phone';
    await showMiniPlayer(tester, const MediaItem(
        id: '1', title: 'First', artist: 'Artist', displaySubtitle: credits, album: album));
    final output = find.text('This device');
    expect(tester.getTopLeft(find.text('First')).dy, lessThan(tester.getTopLeft(find.text(credits)).dy));
    expect(tester.getTopLeft(find.text(credits)).dy, lessThan(tester.getTopLeft(find.text(album)).dy));
    expect(tester.getTopLeft(output).dx, greaterThan(tester.getTopRight(find.text(album)).dx));

    await tester.binding.setSurfaceSize(const Size(320, 568));
    await tester.pump();
    expect(tester.getTopLeft(output).dy, greaterThanOrEqualTo(tester.getBottomLeft(find.text(album)).dy));
    expect(tester.getTopRight(output).dx, lessThanOrEqualTo(tester.getTopLeft(find.byTooltip('Previous track')).dx));
    services.player.mediaItem.add(const MediaItem(id: '2', title: 'Second', artist: 'Artist'));
    await tester.pumpAndSettle();
    expect(find.text(album), findsNothing);
    expect(find.text('Artist'), findsOneWidget);
    expect(output, findsOneWidget);
  });

  Future<void> reportPosition(WidgetTester tester, Duration position, {String? elapsed}) async {
    services.player.positions.add(position);
    await tester.pumpAndSettle();
    if (elapsed != null) expect(find.text(elapsed), findsOneWidget);
  }

  for (final compact in [true, false]) {
    testWidgets('the ${compact ? 'mini' : 'full'} player keeps both clocks and the slider still', (tester) async {
      final player = services.player;
      addTearDown(() => player.positions.add(Duration.zero));
      Future<void> show(Duration duration) async {
        await tester.pumpWidget(MaterialApp(home: Scaffold(
          body: PlaybackProgress(duration: duration, compact: compact),
        )));
      }

      List<double> colons(String label) {
        final time = find.text(label);
        expect(time, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(time);
        expect(tester.widget<Text>(time).style!.fontFeatures, contains(const FontFeature.tabularFigures()));
        return [
          for (final colon in ':'.allMatches(label))
            tester.getTopLeft(time).dx + paragraph.getBoxesForSelection(
              TextSelection(baseOffset: colon.start, extentOffset: colon.end),
            ).single.left,
        ];
      }

      Future<(Rect, List<double>)> sample(int seconds, String elapsed, String left) async {
        await reportPosition(tester, Duration(seconds: seconds));
        return (tester.getRect(find.byType(Slider)), [...colons(elapsed), ...colons(left)]);
      }

      await show(const Duration(minutes: 20));
      final (bar, marks) = await sample(599, '09:59', '-10:01');
      for (final (second, elapsed, left) in [
        (600, '10:00', '-10:00'), (601, '10:01', '-09:59'), (611, '10:11', '-09:49'),
        (622, '10:22', '-09:38'), (1200, '20:00', '-00:00'),
      ]) {
        final (slider, positions) = await sample(second, elapsed, left);
        expect(slider, bar);
        expect(positions, marks);
      }
      await show(const Duration(hours: 2));
      final (wide, before) = await sample(3599, '0:59:59', '-1:00:01');
      final (after, positions) = await sample(3601, '1:00:01', '-0:59:59');
      expect(after, wide);
      expect(positions, before);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('wide mini player seeks, opens the queue and adapts to a smaller window', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1194, 834));
    final player = services.player;
    player.positions.add(const Duration(minutes: 2, seconds: 56));
    await showMiniPlayer(tester, const MediaItem(id: '1', title: 'First', duration: Duration(minutes: 7)));
    expect(find.text('2:56'), findsOneWidget);
    expect(find.text('-4:04'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byTooltip('Play on: This device'), findsOneWidget);
    expect(find.byIcon(Icons.volume_up), findsNothing);
    final slider = find.byType(Slider);
    final touch = await tester.startGesture(tester.getCenter(slider));
    await tester.pump(const Duration(milliseconds: 300));
    final bar = tester.widget<InkWell>(find.byKey(const ValueKey('mini-player')));
    expect(bar.splashFactory, NoSplash.splashFactory);
    expect(bar.highlightColor, Colors.transparent);
    await touch.moveBy(const Offset(24, 0));
    await tester.pump();
    await touch.moveBy(const Offset(24, 0));
    await tester.pump();
    final preview = tester.widget<Slider>(slider).value;
    expect(preview, greaterThan(tester.widget<Slider>(slider).max / 2));
    expect(player.sought, isNull);
    await touch.up();
    await tester.pump();
    final forward = player.sought!;
    expect(forward.inMilliseconds, preview.round());
    expect(tester.widget<Slider>(slider).value, closeTo(preview, 1));
    await reportPosition(tester, const Duration(minutes: 2, seconds: 57));
    expect(tester.widget<Slider>(slider).value, closeTo(preview, 1));

    // Reverse direction before the renderer confirms the first seek.
    await tester.tap(slider);
    await tester.pumpAndSettle();
    expect(player.sought!.inSeconds, closeTo(210, 1));
    expect(find.byType(NowPlayingPage), findsNothing);
    await reportPosition(tester, forward, elapsed: '3:30');
    await reportPosition(tester, const Duration(minutes: 3, seconds: 29), elapsed: '3:30');
    await reportPosition(tester, const Duration(minutes: 3, seconds: 31), elapsed: '3:31');
    await reportPosition(tester, const Duration(minutes: 8));
    expect(find.text('-0:00'), findsOneWidget);
    await tester.tap(find.text('Queue'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Clear queue'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.binding.setSurfaceSize(const Size(720, 480));
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Queue'), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(320, 568));
    await tester.pumpAndSettle();
    expect(find.text('Queue'), findsNothing);
    expect(find.byType(Slider), findsNothing);
    expect(find.byTooltip('Next track'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('Now Playing releases pending seeks on confirmation, timeout, track change or failure', (tester) async {
    final player = services.player;
    const item = MediaItem(id: '1', title: 'First', duration: Duration(minutes: 7));
    queueItem(item);
    await tester.pumpWidget(const MaterialApp(home: NowPlayingPage()));
    await reportPosition(tester, const Duration(seconds: 30), elapsed: '0:30');
    final slider = find.descendant(of: find.byType(PlaybackProgress), matching: find.byType(Slider));

    await tester.tap(slider);
    await tester.pump();
    await reportPosition(tester, player.sought! + const Duration(seconds: 2), elapsed: '3:32');
    await reportPosition(tester, const Duration(seconds: 45), elapsed: '0:45');

    await tester.tap(slider);
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('3:30'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('0:45'), findsOneWidget);

    await tester.tap(slider);
    await tester.pump();
    player.mediaItem.add(item.copyWith(id: '2', title: 'Second'));
    await reportPosition(tester, Duration.zero, elapsed: '0:00');
    expect(find.text('Second'), findsOneWidget);

    player.failSeek = true;
    await tester.tap(slider);
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(SnackBar), matching: find.textContaining('Could not seek')), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  void reduceMotion(WidgetTester tester) {
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearAccessibilityFeaturesTestValue);
    platform.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
  }

  void expectStaticLine(WidgetTester tester, Finder line, {int maxLines = 1}) {
    final text = tester.widget<RichText>(find.descendant(of: line, matching: find.byType(RichText)));
    expect(text.maxLines, maxLines);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(find.ancestor(of: line, matching: find.byType(FittedBox)), findsNothing);
    expect(find.ancestor(of: line, matching: find.byType(ShaderMask)), findsNothing);
  }

  for (final (width, larger) in [(320.0, false), (390.0, true), (720.0, true), (1194.0, true)]) {
    testWidgets('only the long title scrolls after a pause at width $width (larger: $larger)', (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(Size(width, 834));
      await showMiniPlayer(tester, const MediaItem(id: '1', title: 'First'));
      final size = services.largerMiniPlayer(tester.element(find.byType(MiniPlayer)));
      final previous = size.value;
      addTearDown(() => size.setEnabled(previous));
      await size.setEnabled(larger);
      await tester.pump();
      final first = tester.getTopLeft(find.text('First'));
      await tester.pump(const Duration(seconds: 9));
      expect(tester.getTopLeft(find.text('First')), first);
      const title = 'A recording with a very long title and a remix credit';
      const artist = 'The full name of the orchestra and the conductor';
      const album = 'A collection of the best live recordings, volume one';
      services.player.mediaItem.add(const MediaItem(
          id: '2', title: title, artist: artist, album: album, duration: Duration(minutes: 7)));
      await tester.pump();
      await tester.pump();
      final heading = find.text(title);
      final mask = find.ancestor(of: heading, matching: find.byType(ShaderMask));
      expect(tester.widget<ShaderMask>(mask).blendMode, BlendMode.dstIn);
      final details = [
        if (larger) ...[find.text(artist), find.text(album)] else find.text('$artist · This device'),
      ];
      final starts = {for (final line in details) line: tester.getTopLeft(line)};
      await tester.pump(const Duration(milliseconds: 2900));
      expect(tester.getTopLeft(heading).dx, closeTo(first.dx, 0.1));
      await tester.pump(const Duration(seconds: 2));
      expect(tester.getTopLeft(heading).dx, lessThan(first.dx));
      for (final line in details) {
        expectStaticLine(tester, line);
        expect(tester.getTopLeft(line), starts[line]);
      }

      reduceMotion(tester);
      await tester.pumpAndSettle();
      expectStaticLine(tester, heading);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  testWidgets('Now Playing follows only the active remote home and hides the source on WiiM', (tester) async {
    final player = services.player;
    final phone = player.localOutput;
    final speaker = RendererOutput(_Speaker());
    addTearDown(() async {
      player.outputListenable.value = phone;
      phone.playingFromCache.value = null;
      phone.preloadHome.value = null;
      services.homes.proxy.routes.clear();
      await speaker.dispose();
    });
    queueItem(const MediaItem(id: '1', title: 'First'));
    player.report(0);
    services.homes.setRoute('away', const HomeStatus(HomeState.connected, viaSatellite: true));
    services.homes.setRoute('near', const HomeStatus(HomeState.connected, atHome: true));
    await tester.pumpWidget(const MaterialApp(home: NowPlayingPage()));
    await tester.pumpAndSettle();
    final cache = find.text('Offline copy');
    final streaming = find.text('Streaming');
    phone.preloadHome.value = 'away';
    await tester.pump();
    expect(cache, findsNothing);
    expect(streaming, findsNothing);
    phone.playingFromCache.value = true;
    await tester.pump();
    expect(cache, findsOneWidget);
    phone.playingFromCache.value = false;
    await tester.pump();
    expect(cache, findsNothing);
    expect(streaming, findsOneWidget);
    phone.preloadHome.value = 'near';
    await tester.pump();
    expect(streaming, findsNothing);
    services.homes.setRoute('near', const HomeStatus(HomeState.connected));
    await tester.pump();
    expect(streaming, findsOneWidget);
    for (final route in [
      const HomeStatus(HomeState.unreachable),
      const HomeStatus(HomeState.connected, atHome: true),
    ]) {
      services.homes.setRoute('near', route);
      await tester.pump();
      expect(streaming, findsNothing);
    }
    phone.preloadHome.value = 'away';
    await tester.pump();
    expect(streaming, findsOneWidget);
    player.outputListenable.value = speaker;
    await tester.pumpAndSettle();
    expect(streaming, findsNothing);
    expect(cache, findsNothing);
    player.outputListenable.value = phone;
    await tester.pumpAndSettle();
    expect(streaming, findsOneWidget);
    phone.preloadHome.value = null;
    await tester.pump();
    expect(streaming, findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  Future<void> dragVolume(WidgetTester tester, List<int> writes) async {
    await tester.tap(find.byIcon(Icons.volume_up));
    await tester.pumpAndSettle();
    final slider = find.byType(Slider);
    final length = tester.getSize(slider).width; // Rotated a quarter turn.
    expect(length, greaterThan(240));
    final center = tester.getCenter(slider);
    await tester.tapAt(center - Offset(0, length * 0.35));
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(tester.widget<Slider>(slider).value, closeTo(0.15, 0.001));

    // Grab just above the thumb and hold. Only a drag may change the level.
    final nearThumb = center + Offset(0, (length - 48) * 0.35 - 8);
    final touch = await tester.startGesture(nearThumb);
    await tester.pump(const Duration(milliseconds: 300));
    expect(writes, isEmpty);
    await touch.moveBy(const Offset(0, -24));
    await tester.pump();
    await touch.moveBy(const Offset(0, -12));
    await tester.pump();
    expect(writes, isNotEmpty);
    expect(writes, everyElement(inInclusiveRange(16, 33)));
    await touch.up();
    await tester.pumpAndSettle();
    expect(writes.last, inInclusiveRange(16, 33));
  }

  testWidgets('phone volume in the mini player ignores taps and drags from the current level', (tester) async {
    const channel = MethodChannel('org.minstrelplayer/volume');
    const changes = MethodChannel('org.minstrelplayer/volume/changes');
    final messenger = tester.binding.defaultBinaryMessenger;
    final writes = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'get') return 0.15;
      if (call.method == 'set') writes.add(((call.arguments as double) * 100).round());
      return null;
    });
    messenger.setMockMethodCallHandler(changes, (_) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(changes, null);
    });
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(844, 390));
    await showMiniPlayer(tester, const MediaItem(id: '1', title: 'First'));
    await tester.pumpAndSettle();
    await dragVolume(tester, writes);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('the output button scrolls long speaker names and allows two lines when still', (tester) async {
    final player = services.player;
    final phone = player.output;
    final speaker = _Speaker();
    await showMiniPlayer(tester, const MediaItem(id: '1', title: 'First'));
    expectStaticLine(tester, find.text('This device'), maxLines: 2);
    final output = RendererOutput(speaker);
    addTearDown(() async {
      player.outputListenable.value = phone;
      await output.dispose();
    });
    player.outputListenable.value = output;
    await tester.pump();
    await tester.pump();
    final center = tester.getCenter(find.byKey(const ValueKey('mini-player'))).dy;
    expect(tester.getCenter(find.byType(PlaybackVolume)).dy, center);
    expect(tester.getCenter(find.byTooltip('Play on: ${speaker.name}')).dy, center);
    final name = find.text(speaker.name);
    final start = tester.getTopLeft(name);
    await tester.pump(const Duration(seconds: 6));
    expect(tester.getTopLeft(name).dx, lessThan(start.dx));
    expect(find.byTooltip('Play on: ${speaker.name}'), findsOneWidget);
    reduceMotion(tester);
    await tester.pumpAndSettle();
    expectStaticLine(tester, name, maxLines: 2);
    expect(find.text('15'), findsOneWidget);
    expect(find.byType(Slider), findsNothing);
    await dragVolume(tester, speaker.writes);
    expect(speaker.level, speaker.writes.last);
    expect(find.text('${speaker.level}'), findsOneWidget);
    expect(find.byType(NowPlayingPage), findsNothing);
    player.outputListenable.value = phone;
    await tester.pumpAndSettle();
    expect(find.text('This device'), findsOneWidget);
    expect(find.byType(Slider), findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('mini player keeps previous and next on either side of the playback control', (tester) async {
    final player = services.player;
    await showMiniPlayer(tester, const MediaItem(id: '1', title: 'First'));
    final previous = find.byIcon(Icons.skip_previous);
    final next = find.byIcon(Icons.skip_next);
    final play = find.byIcon(Icons.play_arrow);
    expect(tester.getCenter(previous).dx, lessThan(tester.getCenter(play).dx));
    expect(tester.getCenter(next).dx, greaterThan(tester.getCenter(play).dx));
    await tester.tap(previous);
    await tester.tap(play);
    player.report(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.pause));
    player.report(0, state: AudioProcessingState.buffering);
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(previous, findsOneWidget);
    await tester.tap(next);
    expect(player.transport, ['previous', 'play', 'pause', 'next']);
    expect(find.byType(NowPlayingPage), findsNothing);
  });

  testWidgets('Now Playing keeps volume visible and separates the controls from the output', (tester) async {
    final player = services.player;
    final phone = player.output;
    queueItem(const MediaItem(
      id: '1',
      title: 'Symphony No. 9 in D minor, Op. 125 "Choral": IV. Presto – Allegro assai',
      artist: 'Berliner Philharmoniker, Herbert von Karajan',
      album: 'Beethoven: The Symphonies',
      duration: Duration(minutes: 24),
      extras: {'composer': 'Ludwig van Beethoven', 'format': 'FLAC 24/96'},
    ));
    final output = RendererOutput(_Speaker());
    addTearDown(() async {
      player.outputListenable.value = phone;
      await output.dispose();
      await tester.binding.setSurfaceSize(null);
    });
    player.outputListenable.value = output;
    await tester.binding.setSurfaceSize(const Size(844, 390)); // iPhone 14, turned
    await tester.pumpWidget(const MaterialApp(home: NowPlayingPage()));
    await tester.pump();
    await tester.pump();
    final number = find.text('15');
    final volume = find.descendant(of: find.byType(PlaybackVolume), matching: find.byType(Slider));
    expect(number, findsOneWidget);
    expect(tester.getRect(number).bottom, lessThanOrEqualTo(390));
    expect(tester.getRect(volume).bottom, lessThanOrEqualTo(390));

    final modes = services.shuffleAndRepeat;
    final previous = modes.value;
    addTearDown(() => modes.setEnabled(previous));
    for (final (size, showModes) in const [(Size(390, 844), false), (Size(1194, 834), true)]) {
      await modes.setEnabled(showModes);
      await tester.binding.setSurfaceSize(size);
      await tester.pump();
      expect(tester.getRect(number).bottom, lessThanOrEqualTo(size.height));
      expect(tester.getRect(volume).bottom, lessThanOrEqualTo(size.height));
      expect(tester.getRect(find.byType(CoverArt)).width, greaterThan(200));
      final controls = tester.getRect(find.byType(PlaybackControls));
      for (final chip in [find.byType(Chip), find.byType(ActionChip)]) {
        expect(tester.getRect(chip).top - controls.bottom, greaterThanOrEqualTo(12));
      }
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('queue follows the exact occurrence and artwork preference during playback', (tester) async {
    final player = services.player;
    final first = directory.tracks.first as DidlItem;
    final second = didl([track('two', 'Second', album: 'Another album')]).single as DidlItem;
    player.loadTracks([first, second, first]);
    player.report(2, playing: false);
    addTearDown(() {
      player.loadTracks(const []);
      player.moved = null;
      player.removed = null;
    });
    addTearDown(() => services.trackArtwork.setEnabled(false));
    await tester.pumpWidget(const MaterialApp(home: NowPlayingPage()));
    await tester.tap(find.byTooltip('Queue'));
    await tester.pumpAndSettle();

    Finder row(int number) => find.widgetWithText(ListTile, '$number');
    final bars = find.byType(PlayingBars);
    final active = find.ancestor(of: bars, matching: find.byType(ListTile));
    expect(find.byType(CoverArt), findsNothing);
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    expect(tester.element(active), tester.element(row(3)));
    expect(tester.widget<ListTile>(row(1)).tileColor, isNull);
    final primary = Theme.of(tester.element(active)).colorScheme.primary;
    expect(tester.widget<ListTile>(row(3)).tileColor, primary.withValues(alpha: 0.08));
    expect(find.byIcon(Icons.drag_handle), findsNWidgets(2));
    expect(find.descendant(of: active, matching: find.byIcon(Icons.drag_handle)), findsNothing);
    expect(tester.getSize(find.byType(ReorderableDragStartListener).first), const Size(48, 40));

    final queued = tester.getRect(row(3));
    await tester.longPress(row(3));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    expect(tester.getRect(row(3)), queued);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(tester.getRect(row(3)), queued);

    await services.trackArtwork.setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.byType(CoverArt), findsNWidgets(3));
    expectTrackArtwork(tester, active, 32);
    expect(tester.widget<ListTile>(active).subtitle, isNull);
    final details = services.trackDetails;
    addTearDown(() => details.enabled.setEnabled(false));
    await details.enabled.setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('Walter · Album'), findsNWidgets(2));
    expect(find.descendant(of: row(2), matching: find.text('Walter · Another album')), findsOneWidget);
    final cover = find.descendant(of: active, matching: find.byType(CoverArt));
    expect(tester.getRect(bars), tester.getRect(cover));
    expectTrackArtwork(tester, active, 44);
    expect(tester.widget<CoverArt>(cover).uri, first.albumArt);
    await tester.tap(find.text('Second'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.element(active), tester.element(row(2)));
    expect(tester.widget<CoverArt>(cover).uri, second.albumArt);
    final artist = details.fields[TrackDetailField.artist]!;
    addTearDown(() => artist.setEnabled(true));
    await artist.setEnabled(false);
    await tester.pump();
    expect(find.descendant(of: active, matching: find.text('Another album')), findsOneWidget);
    expect(find.descendant(of: bars, matching: find.byType(CustomPaint)), findsOneWidget);
    expect(tester.widget<ListTile>(row(3)).tileColor, isNull);

    player.report(1, state: AudioProcessingState.buffering);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.hourglass_empty_rounded), findsOneWidget);
    player.report(1, state: AudioProcessingState.completed);
    await tester.pumpAndSettle();
    expect(bars, findsNothing);
    expect(tester.widget<ListTile>(row(2)).tileColor, isNull);
    expect(find.descendant(of: row(2), matching: find.byIcon(Icons.drag_handle)), findsNothing);

    final list = tester.widget<ReorderableListView>(find.byType(ReorderableListView));
    list.onReorderItem!(0, 2);
    expect(player.moved, (0, 2));
    await tester.drag(row(3), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(player.removed, 2);
    expect(row(3), findsNothing);
    expect(find.text('Second'), findsOneWidget);
    expect(find.byType(CoverArt), findsNWidgets(2));
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('the playing row follows the active queue, including a replacement at the same index', (tester) async {
    final player = services.player;
    addTearDown(() => player.loadTracks(const []));
    await services.trackArtwork.setEnabled(true);
    addTearDown(() => services.trackArtwork.setEnabled(false));
    await browse(tester);
    await tap(tester, 'The album');
    final tracks = directory.tracks.whereType<DidlItem>().take(2);
    final indicator = find.byType(PlayingBars);
    Finder activeRow() => find.ancestor(of: indicator, matching: find.byType(ItemTile));
    player.loadTracks(tracks);
    player.report(0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(indicator, findsOneWidget);
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'First');
    expect(tester.getRect(indicator), tester.getRect(find.descendant(of: activeRow(), matching: find.byType(CoverArt))));
    expect(find.bySemanticsLabel(RegExp('Now playing')), findsWidgets);
    player.report(1);
    await tester.pump();
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'Second');
    player.loadTracks(tracks.toList().reversed);
    await tester.pump();
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'First');
    await services.trackArtwork.setEnabled(false);
    await tester.pump();
    expect(indicator, findsOneWidget);
    expect(find.descendant(of: activeRow(), matching: find.byType(CoverArt)), findsNothing);
    player.report(1, playing: false);
    await tester.pumpAndSettle();
    expect(find.descendant(of: indicator, matching: find.byIcon(Icons.pause_rounded)), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Paused')), findsWidgets);
    expect(tester.widget<ItemTile>(activeRow()).item.title, 'First');
    for (final state in [AudioProcessingState.loading, AudioProcessingState.buffering]) {
      player.report(0, state: state, playing: state == AudioProcessingState.buffering);
      await tester.pumpAndSettle();
      expect(find.descendant(of: indicator, matching: find.byIcon(Icons.hourglass_empty_rounded)), findsOneWidget);
      expect(tester.widget<ItemTile>(activeRow()).item.title, 'Second');
    }
    player.report(0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.descendant(of: indicator, matching: find.byType(CustomPaint)), findsOneWidget);
    for (final state in [AudioProcessingState.idle, AudioProcessingState.completed, AudioProcessingState.error]) {
      player.report(0, state: state);
      await tester.pumpAndSettle();
      expect(indicator, findsNothing);
    }
  });

  testWidgets('playlist occurrences, album references and server boundaries identify one row', (tester) async {
    final player = services.player;
    addTearDown(() => player.loadTracks(const []));
    reduceMotion(tester);
    Future<void> showEntry(String xml, {String? serverUdn}) async {
      player.loadTracks(didl([xml], serverUdn: serverUdn).cast<DidlItem>());
      await tester.pumpAndSettle();
    }

    const serverId = 'uuid:server';
    final list = didl([
      for (final id in ['first', 'second'])
        track(id, 'Repeated')
            .replaceFirst('parentID="p"', 'parentID="list" refID="song"')
            .replaceFirst('/$id.flac', '/shared.flac'),
    ], serverUdn: serverId).cast<DidlItem>();
    final album = track('song', 'Repeated');
    directory.tracks..clear()..addAll(list);
    await browse(tester);
    await tap(tester, 'The album');
    final indicator = find.byType(PlayingBars);
    player.report(0);
    await showEntry(list.last.rawXml, serverUdn: serverId);
    expect(indicator, findsOneWidget);
    expect(find.descendant(of: indicator, matching: find.byIcon(Icons.play_arrow_rounded)), findsOneWidget);
    final active = find.ancestor(of: indicator, matching: find.byType(ItemTile));
    expect(tester.widget<ItemTile>(active).item.id, 'second');

    // A restored entry can lack a server UDN. Both rows share one audio URL.
    await showEntry(list.last.rawXml);
    expect(tester.widget<ItemTile>(active).item.id, 'second');
    final other = list.last.rawXml.replaceFirst('192.168.1.9:9790/shared.flac', 'other:9790/shared.flac');
    await showEntry(other);
    expect(indicator, findsNothing);

    await showEntry(album, serverUdn: serverId);
    expect(indicator, findsOneWidget);
    await showEntry(list.last.rawXml, serverUdn: 'uuid:other');
    expect(indicator, findsNothing);
  });

  testWidgets('track artwork is optional in mixed folders and albums, with a header only in albums', (tester) async {
    await browse(tester);
    Finder row(String title) => find.widgetWithText(ItemTile, title);
    Finder artwork(String title) => find.descendant(of: row(title), matching: find.byType(CoverArt));

    final header = find.byWidgetPredicate((widget) => widget is CoverArt && widget.size == 160);
    expect(artwork('Loose track'), findsNothing);
    expect(header, findsNothing);
    await tap(tester, 'The album');
    expect(header, findsOneWidget);
    expect(find.descendant(of: find.byType(ItemTile), matching: find.byType(CoverArt)), findsNothing);
    final compactHeight = tester.getSize(row('Third')).height;
    await services.trackArtwork.setEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.widget<CoverArt>(artwork('First')).uri, Uri.parse('http://192.168.1.9:9790/art/one.jpg'));
    expect(tester.widget<CoverArt>(artwork('Second')).uri, Uri.parse('http://192.168.1.9:9790/art/two.jpg'));
    expect(tester.widget<CoverArt>(artwork('Third')).uri, isNull);
    expect(tester.getSize(artwork('Third')), const Size.square(32));
    expect(tester.getRect(artwork('Third')).right, lessThanOrEqualTo(tester.getRect(find.text('3')).left));
    expect(tester.getRect(find.text('3')).right, lessThanOrEqualTo(tester.getRect(find.text('Third')).left));
    expect(artwork('Film'), findsNothing);
    expect(tester.getSize(row('Third')).height, compactHeight);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(row('Loose track'), findsOneWidget);
    expect(header, findsNothing);
    expect(tester.widget<CoverArt>(artwork('Loose track')).uri, Uri.parse('http://192.168.1.9:9790/art/loose.jpg'));
    expect(tester.getSize(artwork('Loose track')), const Size.square(32));
    await tap(tester, 'The album');
    expectTrackArtwork(tester, row('First'), 32);
    expect(header, findsOneWidget);

    final details = services.trackDetails.enabled;
    final previous = details.value;
    addTearDown(() => details.setEnabled(previous));
    await details.setEnabled(true);
    await tester.pumpAndSettle();
    expectTrackArtwork(tester, row('First'), 44);
    expectTrackArtwork(tester, row('Second'), 44);
    // Third has no details even though the second line is enabled.
    expectTrackArtwork(tester, row('Third'), 32);
    expect(tester.getSize(row('Third')).height, compactHeight);
    expect(artwork('Film'), findsNothing);
    await services.trackArtwork.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.byType(ItemTile), findsNWidgets(4));
    expect(find.descendant(of: find.byType(ItemTile), matching: find.byType(CoverArt)), findsNothing);
    expect(find.text('3'), findsOneWidget);
    expect(tester.getSize(row('Third')).height, compactHeight);
  });
}
