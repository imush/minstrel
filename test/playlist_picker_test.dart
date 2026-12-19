import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/car/car_library.dart';
import 'package:minstrel/car/car_services.dart';
import 'package:minstrel/pages/browse_page.dart';
import 'package:minstrel/pages/search_page.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel/widgets/playing_track.dart';
import 'package:minstrel/widgets/playlist_picker.dart';
import 'package:minstrel/widgets/track_info.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_fixtures.dart' as fixtures;

String _playlistXml(String id, {bool restricted = false, String title = 'Mix', String? parent}) =>
    '<container id="$id" parentID="${parent ?? id.split("/").first}" restricted="${restricted ? 1 : 0}"><dc:title>$title</dc:title>'
    '<upnp:class>${DidlContainer.playlistClass}</upnp:class></container>';

class _Directory extends ContentDirectory {
  final writes = <(String, String, String)>[];
  final browseRequests = <(String, int)>[];
  final folderContents = <String, String>{};
  final renamed = <String, String>{};
  final folderCreation = <String>{};
  final actions = {'CreateObject', 'CreateReference'};
  int probes = 0;
  bool refuseAppend = false;
  String? lostAppendReply;
  bool prependReferences = false;
  bool shortPages = false;
  bool wholeTreeWritable = false;
  String? emptyFolder;
  String? browseFailure;
  final entries = ['101', '102', '103', '104'];
  final sources = {'101': '42', '102': '17', '103': '42', '104': '29'};
  String? restrictedEntry;
  String? entryWithArtist;
  void Function()? afterRemoval;
  Object? writeError;
  Completer<void>? reading;
  String? readingFolder;
  Completer<void>? appending;

  _Directory({String host = '192.168.1.42'})
      : super(
          SoapClient(MockClient((req) async => throw StateError('Unexpected HTTP request: ${req.url}'))),
          UpnpService(serviceType: 'ContentDirectory', serviceId: 'cd',
              controlUrl: Uri.http(host, '/control'), eventSubUrl: Uri.http(host, '/events'),
              scpdUrl: Uri.http(host, '/scpd')),
        );

  @override
  Future<Set<String>> playlistActions() async {
    probes++;
    return actions;
  }

  String _folderXml(String id, String parent, String title, {bool? writable, String? art}) {
    writable ??= wholeTreeWritable || ['Party', 'Private', 'Empty'].contains(id);
    return '<container id="$id" parentID="$parent" restricted="${writable ? 0 : 1}"><dc:title>$title</dc:title>'
        '<upnp:class>object.container.storageFolder</upnp:class>'
        '${art == null ? "" : "<upnp:albumArtURI>$art</upnp:albumArtURI>"}'
        '${writable ? "<upnp:createClass>${DidlContainer.playlistClass}</upnp:createClass>" : ""}'
        '${folderCreation.contains(id) ? "<upnp:createClass>object.container.storageFolder</upnp:createClass>" : ""}</container>';
  }

  @override
  Future<DidlObject?> metadata(String id) async {
    if (id == '0') return parseDidlLite(wrapDidlLite(_folderXml('0', '-1', 'Server'))).single;
    final playlist = id.endsWith('/mix');
    if (!playlist && !entries.contains(id)) {
      return folderContents.values.expand((xml) => parseDidlLite(wrapDidlLite(xml)))
          .where((entry) => entry.id == id).firstOrNull;
    }
    final xml = playlist ? _playlistXml(id, title: renamed[id] ?? 'Mix') : _entryXml('Private/mix', id);
    return parseDidlLite(wrapDidlLite(xml)).single;
  }

  String _entryXml(String playlistId, String entry) {
    final source = sources[entry];
    final title = source == '42' ? 'Same recording' : 'Recording ${source ?? entry}';
    return '<item id="$entry" parentID="$playlistId" restricted="${entry == restrictedEntry ? 1 : 0}"'
        '${source == null ? '' : ' refID="$source"'}><dc:title>$title</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '${entry == entryWithArtist ? '<upnp:artist>Soloist</upnp:artist><upnp:album>Recital</upnp:album>' : ''}'
        '<upnp:albumArtURI>http://192.168.1.9:9790/art/$source.jpg</upnp:albumArtURI></item>';
  }

  String _contents(String id) => folderContents[id] ?? switch (id) {
      '0' => _folderXml('pc', '0', 'PC Directory'),
      'pc' => _folderXml('Party', 'pc', 'Party') + _folderXml('Private', 'pc', 'Private') +
          _folderXml('Music', 'pc', 'Music'),
      'Private' || 'Party' when id != emptyFolder => _playlistXml('$id/mix') +
          (shortPages ? _playlistXml('$id/more', title: 'More songs') : ''),
      'Music' when wholeTreeWritable => _folderXml('Empty', 'Music', 'Empty'),
      'Music' => _playlistXml('Music/mix'),
      _ when id.endsWith('/mix') => entries.map((entry) => _entryXml(id, entry)).join(),
      _ => '',
    };

  @override
  Future<BrowseResult> browse(String id, {int start = 0, int count = 200, String filter = '*', String sort = ''}) async {
    browseRequests.add((id, start));
    if (id == browseFailure) throw StateError('Folder temporarily unavailable');
    if (reading != null && (readingFolder == null || readingFolder == id)) await reading!.future;
    final children = fixtures.didl([_contents(id)], serverUdn: 'uuid:test');
    return fixtures.browsePage(children, start, shortPages ? 1 : count);
  }

  @override
  Future<String?> containerShortcut(String name) async => null;

  @override
  Future<String> searchCapabilities() async => 'dc:title';

  @override
  Future<BrowseResult> search(String containerId, String criteria, {int start = 0, int count = 200}) =>
      browse('album', start: start, count: count);

  @override
  Future<String> createFolder(String parentId, String title) async {
    writes.add(('mkdir', parentId, title));
    if (writeError case final error?) throw error;
    final id = 'folder-${writes.length}';
    folderContents[parentId] = _contents(parentId) + _folderXml(id, parentId, title, writable: true);
    return id;
  }

  @override
  Future<String> createPlaylist(String folderId, String title) async {
    writes.add(('create', folderId, title));
    final id = '$folderId/new';
    folderContents[folderId] = _contents(folderId) + _playlistXml(id, title: title);
    return id;
  }

  @override
  Future<String> addToPlaylist(String playlistId, String trackId) async {
    writes.add(('append', playlistId, trackId));
    if (appending != null) await appending!.future;
    if (refuseAppend) throw UpnpActionException('CreateReference', code: 713);
    final id = 'reference-${writes.length}';
    entries.insert(prependReferences ? 0 : entries.length, id);
    sources[id] = trackId;
    if (trackId == lostAppendReply) throw TimeoutException('Lost CreateReference response');
    return id;
  }

  @override
  Future<void> updatePlaylist(String playlistId, List<String> expectedOrder, List<String> newOrder,
      {bool reorderOnly = false}) async {
    expect(actions, contains(reorderOnly ? ContentDirectory.reorderPlaylistAction : ContentDirectory.updatePlaylistAction));
    if (reorderOnly) expect(newOrder, unorderedEquals(expectedOrder));
    writes.add((playlistId, expectedOrder.join(','), newOrder.join(',')));
    if (writeError case final error?) throw error;
    entries.replaceRange(0, entries.length, newOrder);
  }

  @override
  Future<String> movePlaylist(String playlistId, String destinationId, {String? replaceId}) async {
    writes.add((playlistId, destinationId, replaceId ?? ''));
    if (writeError case final error?) throw error;
    return '$destinationId/moved';
  }

  @override
  Future<void> renamePlaylist(String playlistId, String currentTitle, String newTitle) async {
    writes.add((playlistId, currentTitle, newTitle));
    if (writeError case final error?) throw error;
    renamed[playlistId] = newTitle;
  }

  @override
  Future<void> destroyObject(String objectId) async {
    writes.add(('delete', objectId, ''));
    if (writeError case final error?) throw error;
    if (objectId == 'Private/mix') {
      entries.clear();
    } else {
      if (!entries.remove(objectId)) throw StateError('Unknown playlist occurrence $objectId');
      afterRemoval?.call();
    }
  }
}

class _Registry extends Fake implements DeviceRegistry {
  late MediaServer source;

  @override
  List<MediaServer> get servers => [source];

  @override
  Stream<void> get changes => const Stream.empty();

  @override
  MediaServer? server(String udn) => udn == source.udn ? source : null;
}

class _Services extends Fake with AppPreferences implements AppServices {
  @override
  final cache = CacheStore(Directory.systemTemp)..enabled = false;
  @override
  final fixtures.LibraryTestPlayer player = fixtures.LibraryTestPlayer();
  @override
  final rendererRecovery = fixtures.LibraryTestRecovery();
  @override
  final SharedPreferences prefs;
  @override
  final DeviceRegistry registry;

  _Services(this.prefs, this.registry);
}

void main() {
  late _Directory directory;
  late MediaServer server;
  late DidlItem track;
  final registry = _Registry();
  late _Services app;

  DidlItem sourceTrack(MediaServer source) => fixtures.didl([
      '<item id="42"><dc:title>Track</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class></item>'],
      serverUdn: source.udn).single as DidlItem;

  String deviceXml({required bool gerbera, required bool subsonic, required String udn, String services = ''}) =>
      '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
      '<UDN>$udn</UDN><friendlyName>Server</friendlyName>'
      '${gerbera ? "<modelName>Gerbera</modelName><manufacturer>Gerbera Contributors</manufacturer>" : ""}'
      '${subsonic ? "<modelName>Subsonic bridge</modelName><manufacturer>Minstrel</manufacturer>" : ""}'
      '$services</device></root>';

  MediaServer makeServer({required bool gerbera, bool subsonic = false, String udn = 'uuid:test'}) => MediaServer(
    UpnpDevice.parseAll(deviceXml(gerbera: gerbera, subsonic: subsonic, udn: udn), Uri.parse('http://server/')).single,
    directory,
  );

  Future<MediaServer> discoverHomeServer({required bool subsonic, required List<String> calls,
      String control = 'ctl/cds', String scpd = 'cds.xml'}) async {
    final location = Uri.parse('http://127.0.0.1:47380/h/home/u/127.0.0.1:7445/d/music/description.xml');
    final discovery = DeviceRegistry(MockClient((request) async {
      if (request.method == 'GET' && request.url == location) {
        final services = '<serviceList><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>'
            '<SCPDURL>$scpd</SCPDURL><controlURL>$control</controlURL></service></serviceList>';
        return http.Response(deviceXml(gerbera: !subsonic, subsonic: subsonic, udn: 'uuid:test', services: services), 200);
      }
      if (request.method == 'GET' && request.url == location.resolve(scpd)) {
        calls.add('SCPD');
        final names = {'Browse', ...directory.actions}.map((name) => '<action><name>$name</name></action>').join();
        return http.Response('<scpd><actionList>$names</actionList></scpd>', 200);
      }
      final action = request.headers['soapaction']?.split('#').last.replaceAll('"', '') ?? request.method;
      calls.add(action);
      expect(request.url, location.resolve('ctl/cds'));
      expect(request.body, contains('<ObjectID>playlist/mix</ObjectID>'));
      if (action == ContentDirectory.renamePlaylistAction || action == ContentDirectory.deletePlaylistAction) {
        return http.Response('<Envelope><${action}Response/></Envelope>', 200);
      }
      if (action != 'Browse') throw StateError('Unexpected $action');
      final children = wrapDidlLite(directory._contents('playlist/mix'));
      return http.Response('<Envelope><BrowseResponse><Result><![CDATA[$children]]></Result>'
          '<TotalMatches>${directory.entries.length}</TotalMatches></BrowseResponse></Envelope>', 200);
    }));
    addTearDown(discovery.dispose);
    expect(await discovery.setHomeServers('home', 'Music room', [location]), isEmpty);
    return discovery.homeServers('home').single;
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    app = _Services(await SharedPreferences.getInstance(), registry);
    AppServices.instance = app;
    addTearDown(app.player.dispose);
  });
  setUp(() async {
    await app.prefs.clear();
    await app.serverPlaylists.setEnabled(true);
    directory = _Directory();
    server = makeServer(gerbera: true);
    registry.source = server;
    track = sourceTrack(server);
  });

  Future<void> tap(WidgetTester tester, String label, {bool tooltip = false}) async {
    await tester.tap(tooltip ? find.byTooltip(label) : find.text(label));
    await tester.pumpAndSettle();
  }

  Future<void> trackList(WidgetTester tester, {bool search = false, Brightness brightness = Brightness.light}) async {
    directory.folderContents['album'] = [
      fixtures.track('42', 'Song Z'),
      fixtures.track('17', 'Song A'),
      fixtures.track('29', 'Song M'),
      fixtures.track('film', 'Film', cls: 'object.item.videoItem.movie'),
    ].join();
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: const Color(0xFF6B4E9B), brightness: brightness),
      home: search ? SearchPage(server: server) : BrowsePage(server: server, containerId: 'album', title: 'Album'),
    ));
    await tester.pumpAndSettle();
    if (search) {
      await tester.enterText(find.byType(TextField), 'Song');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
    }
  }

  Finder rowWithTitle(String title) => find.widgetWithText(ListTile, title);

  Future<Finder> enableArtwork(WidgetTester tester, String title, String id) async {
    final art = find.descendant(of: rowWithTitle(title), matching: find.byType(CoverArt));
    expect(art, findsNothing);
    addTearDown(() => app.trackArtwork.setEnabled(false));
    await app.trackArtwork.setEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.widget<CoverArt>(art).uri, Uri.parse('http://192.168.1.9:9790/art/$id.jpg'));
    return art;
  }

  Finder breadcrumb(String title) => find.widgetWithText(TextButton, title);

  void setScreenSize(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Future<void> nameNewFolder(WidgetTester tester, String title) async {
    await tap(tester, 'New folder');
    expect(find.text('Folder name'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Folder name'), title);
    await tester.pump();
  }

  Future<void> launch(WidgetTester tester, void Function(BuildContext) open) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => open(context),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tap(tester, 'Open');
  }

  Future<void> choosePlaylist(WidgetTester tester, String option) async {
    final row = rowWithTitle(option);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(row).selected, isTrue);
  }

  Iterable<ListTile> destinations(WidgetTester tester) => tester.widgetList<ListTile>(
      find.descendant(of: find.byType(AlertDialog), matching: find.byType(ListTile)));

  void expectSelection(WidgetTester tester, String? id) {
    expect(destinations(tester).where((row) => row.selected).map((row) => row.key),
        [if (id != null) ValueKey(id)]);
  }

  Finder playlistName() => find.widgetWithText(TextFormField, 'Playlist name');

  String? enteredName(WidgetTester tester) => tester.state<FormFieldState<String>>(playlistName()).value;

  Future<void> open(WidgetTester tester, String folder) async {
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Select a folder'), findsOneWidget);
    expectSelection(tester, null);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
    await tap(tester, folder);
  }

  Future<void> rememberMix(WidgetTester tester) async {
    await open(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
  }

  Future<void> editMenu(WidgetTester tester, {bool optIn = true, MediaServer? target,
      String id = 'Private/mix', String? parent, bool restricted = false, VoidCallback? onChanged}) async {
    await app.serverPlaylists.setEnabled(optIn);
    final playlist = fixtures.didl([_playlistXml(id, parent: parent, restricted: restricted)]).single as DidlContainer;
    final source = target ?? server;
    if (onChanged != null) {
      final subscription = source.changesToPlaylistFolder(playlist.id).listen((_) => onChanged());
      addTearDown(subscription.cancel);
    }
    await launch(tester, (context) {
      final action = serverPlaylistMenu(context, source, playlist);
      showDialog<void>(context: context, builder: (_) => SimpleDialog(children: [?action]));
    });
  }

  Future<void> edit(WidgetTester tester, {VoidCallback? onDeleted}) async {
    await editMenu(tester, onChanged: onDeleted);
    await tap(tester, 'Edit playlist');
  }

  Future<void> pageMenu(WidgetTester tester) async {
    await tester.tap(find.descendant(of: find.byType(AppBar), matching: find.byTooltip('More')));
    await tester.pumpAndSettle();
  }

  Future<void> openPlaylistMenu(WidgetTester tester, {bool restricted = false, bool allActions = false}) async {
    if (allActions) {
      directory.actions.addAll([ContentDirectory.updatePlaylistAction, ContentDirectory.renamePlaylistAction,
        ContentDirectory.movePlaylistAction, ContentDirectory.deletePlaylistAction]);
    }
    directory.folderContents['Private'] = _playlistXml('Private/mix', restricted: restricted);
    await tester.pumpWidget(MaterialApp(
      home: BrowsePage(server: server, containerId: 'Private', title: 'Private'),
    ));
    await tester.pumpAndSettle();
    await tap(tester, 'Mix');
    await pageMenu(tester);
  }

  Future<void> openMove(WidgetTester tester, {String id = 'Private/mix', bool inside = false}) async {
    directory.actions
      ..clear()
      ..add(ContentDirectory.movePlaylistAction);
    directory.folderContents['0'] = directory._folderXml('1', '0', 'PC Directory');
    directory.folderContents['1'] = directory._folderXml('Private', '1', 'Private') +
        directory._folderXml('Party', '1', 'Party');
    if (inside) {
      await openPlaylistMenu(tester);
    } else {
      await editMenu(tester, id: id);
    }
    await tap(tester, 'Move playlist…');
  }

  List<String> visibleOrder(WidgetTester tester) => [...directory.entries]
    ..sort((a, b) => tester.getTopLeft(find.byKey(ValueKey(a))).dy.compareTo(
        tester.getTopLeft(find.byKey(ValueKey(b))).dy));

  Offset handle(WidgetTester tester, String id) => tester.getCenter(find.byKey(ValueKey('drag-$id')));

  Future<TestGesture> dragTo(WidgetTester tester, String id, Offset target, {bool past = false}) async {
    final start = handle(tester, id);
    if (past) target += Offset(0, 5 * (target.dy - start.dy).sign);
    final gesture = await tester.startGesture(start);
    await tester.pump();
    for (var step = 1; step <= 12; step++) {
      await gesture.moveTo(Offset.lerp(start, target, step / 12)!);
      await tester.pump(const Duration(milliseconds: 45));
    }
    return gesture;
  }

  Future<void> move(WidgetTester tester, String id, String pastId, {List<String>? preview}) async {
    final gesture = await dragTo(tester, id, handle(tester, pastId), past: true);
    if (preview != null) expect(visibleOrder(tester), preview);
    await gesture.up();
    await tester.pumpAndSettle();
  }

  Future<void> moveToIndex(WidgetTester tester, int from, int to) async {
    final list = tester.widget<ReorderableListView>(find.byType(ReorderableListView));
    list.onReorderItem!(from, to);
    await tester.pump();
  }

  Future<void> selectTracks(WidgetTester tester, Iterable<String> ids) async {
    for (final id in ids) {
      final checkbox = find.byKey(ValueKey('select-$id'));
      await tester.tap(checkbox);
      await tester.pump();
      expect(tester.widget<Checkbox>(checkbox).value, isTrue);
    }
  }

  Future<void> removeTracks(WidgetTester tester, Iterable<String> ids) async {
    for (final id in ids) {
      await tester.tap(find.byKey(ValueKey('remove-$id')));
      await tester.pumpAndSettle();
    }
  }

  Future<void> tapFolderButton(WidgetTester tester, String title, String tooltip) async {
    final button = find.descendant(of: rowWithTitle(title), matching: find.byTooltip(tooltip));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  Future<void> shortcutAction(WidgetTester tester, String title, String action) async {
    await tapFolderButton(tester, title, 'More');
    await tester.ensureVisible(find.text(action));
    await tap(tester, action);
  }

  testWidgets('folder shortcuts use the original art, jump directly and promote a root folder only once', (tester) async {
    await app.serverPlaylists.setEnabled(false);
    final shortcuts = app.folderShortcuts(server);
    addTearDown(() => shortcuts.save([]));
    const art = 'http://192.168.1.9:9790/art/albums.png';
    directory.shortPages = true;
    directory.folderContents['0'] = directory._folderXml('a', '0', 'Audio') +
        directory._folderXml('p', '0', 'Playlists');
    directory.folderContents['a'] = directory._folderXml('albums', 'a', 'Albums', art: art);
    directory.folderContents['albums'] = directory._folderXml('live', 'albums', 'Live');
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: 'Server')));
    await tester.pumpAndSettle();
    await tap(tester, 'Audio');
    await shortcutAction(tester, 'Albums', 'Add shortcut');
    await tester.pageBack();
    await tester.pumpAndSettle();
    final cover = find.descendant(of: rowWithTitle('Albums'), matching: find.byType(CoverArt));
    expect(tester.widget<CoverArt>(cover).uri, Uri.parse(art));
    expect(find.byIcon(Icons.drag_handle), findsNothing);
    await shortcutAction(tester, 'Playlists', 'Add shortcut');
    expect(rowWithTitle('Playlists'), findsOneWidget);
    double top(String title) => tester.getTopLeft(rowWithTitle(title)).dy;
    expect(top('Albums'), lessThan(top('Playlists')));
    expect(top('Playlists'), lessThan(top('Audio')));
    await shortcutAction(tester, 'Playlists', 'Move shortcut up');
    expect(top('Playlists'), lessThan(top('Albums')));
    await shortcutAction(tester, 'Playlists', 'Move shortcut down');
    expect(top('Albums'), lessThan(top('Playlists')));
    final restarted = _Services(app.prefs, registry);
    addTearDown(restarted.player.dispose);
    expect(restarted.folderShortcuts(makeServer(gerbera: true)).value.map((s) => s.id), ['albums', 'p']);
    expect(app.folderShortcuts(makeServer(gerbera: true, udn: 'uuid:other')).value, isEmpty);
    expect(app.folderShortcuts(MediaServer(server.device, directory, homeId: 'other')).value, isEmpty);

    directory.browseRequests.clear();
    await tap(tester, 'Albums');
    expect(rowWithTitle('Live'), findsOneWidget);
    expect(directory.browseRequests, [('albums', 0)]);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await shortcutAction(tester, 'Albums', 'Remove shortcut');
    expect(rowWithTitle('Albums'), findsNothing);
    await shortcutAction(tester, 'Playlists', 'Remove shortcut');
    expect(top('Audio'), lessThan(top('Playlists')));
    expect(directory.writes, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('dragging a shortcut only changes the pinned rows and respects cancellation', (tester) async {
    setScreenSize(tester, const Size(320, 640));
    final shortcuts = app.folderShortcuts(server);
    addTearDown(() => shortcuts.save([]));
    directory.folderContents['0'] =
        [for (var i = 1; i <= 16; i++) directory._folderXml('f$i', '0', 'Folder $i')].join();
    await shortcuts.save([for (var i = 1; i <= 3; i++) (id: 'f$i', parent: '0', title: 'Folder $i')]);
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: 'Server')));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.drag_handle), findsNWidgets(3));
    expect(tester.getSize(find.byType(ReorderableDragStartListener).first), const Size(48, 48));
    final cancelled = await dragTo(tester, 'f1', handle(tester, 'f3'));
    await cancelled.cancel();
    await tester.pumpAndSettle();
    expect(shortcuts.value.map((s) => s.id), ['f1', 'f2', 'f3']);

    final drag = await dragTo(tester, 'f1', tester.getCenter(rowWithTitle('Folder 5')));
    await drag.up();
    await tester.pumpAndSettle();
    expect(shortcuts.value.map((s) => s.id), ['f2', 'f3', 'f1']);
    expect(handle(tester, 'f1').dy, lessThan(tester.getTopLeft(rowWithTitle('Folder 4')).dy));
    await move(tester, 'f1', 'f2');
    expect(handle(tester, 'f1').dy, lessThan(handle(tester, 'f2').dy));
    expect(directory.browseRequests, [('0', 0)]);
    await tap(tester, 'Filter', tooltip: true);
    expect(find.byIcon(Icons.drag_handle), findsNothing);
    await tap(tester, 'Close filter', tooltip: true);
    expect(shortcuts.value.map((s) => s.id), ['f1', 'f2', 'f3']);
    expect(directory.writes, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('car icons hide shortcuts and folders on this server without navigating', (tester) async {
    registry.source = server = makeServer(gerbera: true, udn: 'uuid:car-$defaultTargetPlatform');
    final shortcuts = app.folderShortcuts(server);
    addTearDown(() => shortcuts.save([]));
    const art = 'http://192.168.1.9:9790/art/all.png';
    directory.shortPages = true;
    directory.folderContents['0'] = directory._folderXml('a', '0', 'Audio') +
        directory._folderXml('p', '0', 'Playlists') +
        fixtures.track('same', 'First') + fixtures.track('same', 'Second');
    directory.folderContents['video'] = directory._folderXml('all', 'video', 'All Video', art: art);
    directory.folderContents['all'] = fixtures.track('v', 'Film', cls: 'object.item.videoItem');
    directory.folderContents['a'] = directory._folderXml('albums', 'a', 'Albums');
    directory.folderContents['albums'] = directory._folderXml('live', 'albums', 'Live');
    await shortcuts.save([
      (id: 'p', parent: '0', title: 'Playlists'),
      (id: 'all', parent: 'video', title: 'All Video'),
      (id: 'albums', parent: 'a', title: 'Albums'),
      (id: 'missing', parent: 'a', title: 'Unavailable'),
    ]);
    final player = fixtures.CarTestPlayer();
    addTearDown(player.dispose);
    final car = CarLibrary(RegistrySource(registry), PhonePlayer(player), fixtures.MemoryHistory());
    app.connectCarShortcuts(car, registry);
    final root = (await car.children(CarLibrary.library)).single.id;
    final rows = await car.children(root);
    expect(rows.map((n) => n.title), ['Playlists', 'All Video', 'Albums', 'Audio', 'First', 'Second']);
    expect(rows[1].art, Uri.parse(art));
    expect(rows[1].browsable, isTrue);
    expect(rows[1].playable, isFalse);
    expect(await car.children(rows[1].id), isEmpty, reason: 'A folder shortcut does not enable video playback');
    expect((await car.children(rows[2].id)).single.title, 'Live');
    final page = await car.children(root, page: 1, pageSize: 3);
    expect(page.map((n) => n.id), rows.skip(3).map((n) => n.id));
    await car.play(page.last.id);
    expect(player.played, ['Second'], reason: 'The track ID still points to its original server row');
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: 'Server')));
    await tester.pumpAndSettle();
    final refreshed = <String>[];
    final changes = car.changed.listen(refreshed.add);
    addTearDown(changes.cancel);
    await tapFolderButton(tester, 'All Video', 'Hide in car');
    expect(refreshed, [endsWith('|video'), root]);
    expect(rowWithTitle('All Video'), findsOneWidget);
    expect((await car.children(root)).map((n) => n.title), ['Playlists', 'Albums', 'Audio', 'First', 'Second']);
    refreshed.clear();
    await move(tester, 'albums', 'all');
    expect(refreshed, [root]);
    final restarted = _Services(app.prefs, registry);
    addTearDown(restarted.player.dispose);
    expect(restarted.folderShortcuts(server).value.map((s) => s.id), ['p', 'albums', 'all', 'missing']);
    expect(restarted.folderShortcuts(server).inCar.map((s) => s.id), ['p', 'albums', 'missing']);
    expect(restarted.folderShortcuts(MediaServer(server.device, directory, homeId: 'other')).showInCar('all'), isTrue);
    await tapFolderButton(tester, 'All Video', 'Show in car');
    expect((await car.children(root)).take(3).map((n) => n.title), ['Playlists', 'Albums', 'All Video']);
    await tapFolderButton(tester, 'Audio', 'Hide in car');
    expect((await car.children(root)).map((n) => n.title), ['Playlists', 'Albums', 'All Video', 'First', 'Second']);
    expect(rowWithTitle('Audio'), findsOneWidget);
    await tapFolderButton(tester, 'Audio', 'Show in car');
    await tap(tester, 'Audio');
    await tapFolderButton(tester, 'Albums', 'Hide in car');
    expect(await car.children(rows[3].id), isEmpty);
    expect((await car.children(root)).map((n) => n.title), isNot(contains('Albums')));
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tapFolderButton(tester, 'Albums', 'Show in car');
    expect((await car.children(rows[3].id)).single.title, 'Albums');
    await tapFolderButton(tester, 'Playlists', 'Hide in car');
    expect((await car.children(root)).map((n) => n.title), isNot(contains('Playlists')));
    await tapFolderButton(tester, 'Playlists', 'Show in car');
    expect(directory.writes, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('an unavailable shortcut can be retried without opening an unrelated folder or losing the link', (tester) async {
    final shortcuts = app.folderShortcuts(server);
    addTearDown(() => shortcuts.save([]));
    await shortcuts.save([(id: 'all', parent: 'video', title: 'All Video'), (id: 'gone', parent: 'a', title: 'Old')]);
    directory.folderContents['other'] = directory._folderXml('all', 'other', 'Photos');
    await tester.pumpWidget(MaterialApp(home: BrowsePage(server: server, containerId: '0', title: 'Server')));
    await tester.pumpAndSettle();
    expect(find.text('Folder unavailable. Tap to retry.'), findsNWidgets(2));
    await move(tester, 'all', 'gone');
    expect(shortcuts.value.first.id, 'gone');
    await shortcutAction(tester, 'Old', 'Remove shortcut');
    expect(rowWithTitle('Old'), findsNothing);
    expect(shortcuts.value.single.id, 'all');
    expect(find.text('Photos'), findsNothing);
    directory.folderContents.clear();
    await tap(tester, 'All Video');
    expect(find.text('Folder unavailable. Tap to retry.'), findsOneWidget);
    directory.folderContents['video'] = directory._folderXml('all', 'video', 'All videos');
    await tap(tester, 'All Video');
    expect(rowWithTitle('All videos'), findsOneWidget);
    expect(find.text('Folder unavailable. Tap to retry.'), findsNothing);
  });

  testWidgets('the open playlist menu edits the current list and refreshes its tracks and name', (tester) async {
    await openPlaylistMenu(tester, allActions: true);
    expect(find.text('Play all'), findsOneWidget);
    expect(find.text('Rename playlist…'), findsOneWidget);
    expect(find.text('Move playlist…'), findsOneWidget);
    expect(find.text('Delete playlist'), findsOneWidget);
    await tap(tester, 'Edit playlist');
    await removeTracks(tester, ['102']);
    await tap(tester, 'Save');
    expect(find.text('Recording 17'), findsNothing);
    expect(find.text('Recording 29'), findsOneWidget);
    await pageMenu(tester);
    await tap(tester, 'Rename playlist…');
    await tester.enterText(playlistName(), 'New mix');
    await tester.pump();
    await tap(tester, 'Rename');
    expect(find.text('New mix'), findsWidgets);
    await pageMenu(tester);
    await tap(tester, 'Rename playlist…');
    expect(enteredName(tester), 'New mix');
    expect(directory.writes, [('Private/mix', '101,102,103,104', '101,103,104'), ('Private/mix', 'Mix', 'New mix')]);
  });

  testWidgets('an empty open playlist permits deletion after confirmation without playback actions', (tester) async {
    directory.entries.clear();
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    await openPlaylistMenu(tester);
    expect(find.text('Play all'), findsNothing);
    expect(find.text('Save a copy…'), findsNothing);
    expect(find.text('Move playlist…'), findsNothing);
    expect(find.text('Rename playlist…'), findsNothing);
    await tap(tester, 'Delete playlist');
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    await pageMenu(tester);
    await tap(tester, 'Delete playlist');
    await tap(tester, 'Delete');
    expect(directory.writes, [('delete', 'Private/mix', '')]);
    expect(find.text('Private'), findsOneWidget);
  });

  testWidgets('moving an open playlist leaves the old location', (tester) async {
    directory.emptyFolder = 'Party';
    await openMove(tester, inside: true);
    await tap(tester, 'Party');
    await tap(tester, 'Move here');
    expect(directory.writes, [('Private/mix', 'Party', '')]);
    expect(find.text('Private'), findsOneWidget);
  });

  testWidgets('a restricted open playlist still plays but offers no changes', (tester) async {
    await openPlaylistMenu(tester, restricted: true, allActions: true);
    expect(find.text('Play all'), findsOneWidget);
    for (final label in ['Edit playlist', 'Rename playlist…', 'Move playlist…', 'Delete playlist']) {
      expect(find.text(label), findsNothing);
    }
  });

  testWidgets('multiple moves preserve individual occurrences and prefer native reorder', (tester) async {
    directory.actions.addAll([ContentDirectory.reorderPlaylistAction, ContentDirectory.deletePlaylistAction]);
    directory.shortPages = true;
    await edit(tester);
    expect(find.text('Same recording'), findsNWidgets(2));
    expect(find.text('Recording 17'), findsOneWidget);
    expect(find.text('Recording 29'), findsOneWidget);
    expect(find.byTooltip('Delete playlist'), findsOneWidget);
    expect(find.byKey(const ValueKey('remove-101')), findsNothing);
    await move(tester, '101', '103');
    final first = visibleOrder(tester);
    expect(first, isNot(directory.entries));
    await move(tester, '104', '101');
    final second = visibleOrder(tester);
    expect(second, isNot(first));
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', second.join(','))]);
  });

  testWidgets('dragging a selection moves it as a block in playlist order until Save', (tester) async {
    directory.actions.add(ContentDirectory.reorderPlaylistAction);
    await edit(tester);
    // Select the two occurrences of the same recording in reverse click order.
    await selectTracks(tester, ['103', '101']);
    await move(tester, '103', '104', preview: ['102', '104', '101', '103']);
    expect(visibleOrder(tester), ['102', '104', '101', '103']);
    await move(tester, '101', '102', preview: ['101', '103', '102', '104']);
    expect(visibleOrder(tester), ['101', '103', '102', '104']);
    // A drag on an unselected row still moves just that row.
    await move(tester, '104', '101');
    expect(visibleOrder(tester), ['104', '101', '103', '102']);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', '104,101,103,102')]);
  });

  testWidgets('the grabbed middle row anchors a live selection and cancelling restores the draft', (tester) async {
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    await edit(tester);
    await moveToIndex(tester, 3, 0);
    final before = visibleOrder(tester);
    await selectTracks(tester, ['103', '101', '104']);
    final first = handle(tester, '104');
    final gesture = await dragTo(tester, '101', handle(tester, '103'));
    expect(visibleOrder(tester), ['102', '104', '101', '103']);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
    await gesture.moveTo(first);
    await tester.pump();
    expect(visibleOrder(tester), ['104', '101', '103', '102']);
    await gesture.moveTo(tester.getBottomLeft(find.byType(ReorderableListView)) - const Offset(0, 60));
    await tester.pump();
    expect(visibleOrder(tester), ['102', '104', '101', '103']);
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(visibleOrder(tester), before);
    expect(directory.writes, isEmpty);
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('select-103'))).value, isTrue);
  });

  Future<TestGesture> hold(WidgetTester tester, Finder start) async {
    final gesture = await tester.startGesture(tester.getCenter(start));
    await tester.pump(kLongPressTimeout);
    await tester.pump();
    return gesture;
  }

  Future<void> longPlaylist(WidgetTester tester) async {
    setScreenSize(tester, const Size(360, 420));
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    for (var id = 105; id <= 120; id++) {
      directory.entries.add('$id');
      directory.sources['$id'] = '$id';
    }
    await edit(tester);
  }

  testWidgets('a fast sweep from the title past the last row includes every crossed entry', (tester) async {
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    await edit(tester);
    final gesture = await hold(tester, find.text('Recording 17'));
    await gesture.moveTo(tester.getBottomRight(find.byType(ReorderableListView)) - const Offset(12, 12));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Remove 3 selected tracks from playlist'), findsNWidgets(3));
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('select-101'))).value, isFalse);
    expect(visibleOrder(tester), directory.entries);
    expect(directory.writes, isEmpty);
  });

  testWidgets('holding checkboxes selects and clears across both edges without moving tracks', (tester) async {
    await longPlaylist(tester);
    final list = tester.getRect(find.byType(ReorderableListView));
    final down = await hold(tester, find.byKey(const ValueKey('select-101')));
    await down.moveTo(list.bottomCenter - const Offset(0, 2));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('select-101')), findsNothing);
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('select-120'))).value, isTrue);
    await down.up();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Remove 20 selected tracks from playlist'), findsWidgets);
    final up = await hold(tester, find.byKey(const ValueKey('select-120')));
    await up.moveTo(list.topCenter + const Offset(0, 2));
    await tester.pumpAndSettle();
    await up.up();
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('select-101'))).value, isFalse);
    await selectTracks(tester, ['101', '103']);
    expect(find.byTooltip('Remove 2 selected tracks from playlist'), findsNWidgets(2));
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a held selection follows edge scrolling beyond its original rows', (tester) async {
    await longPlaylist(tester);
    await selectTracks(tester, ['103', '101']);
    final bottom = tester.getBottomRight(find.byType(ReorderableListView)) - const Offset(28, 2);
    final gesture = await dragTo(tester, '103', bottom);
    await tester.pumpAndSettle();
    final tail = ['120', '101', '103'];
    final positions = [for (final id in tail) tester.getCenter(find.byKey(ValueKey(id))).dy];
    expect(positions[0], lessThan(positions[1]));
    expect(positions[1], lessThan(positions[2]));
    expect(directory.writes, isEmpty);
    await gesture.up();
    await tester.pumpAndSettle();
    await tap(tester, 'Save');
    expect(directory.entries.skip(17), tail);
  });

  testWidgets('another server uses standard reordering even when it lists the Gerbera extension', (tester) async {
    registry.source = server = makeServer(gerbera: false);
    directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.reorderPlaylistAction,
      ContentDirectory.updatePlaylistAction]);
    directory.shortPages = true;
    await edit(tester);
    await moveToIndex(tester, 3, 0);
    expect(visibleOrder(tester), ['104', '101', '102', '103']);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes.take(3), [
      ('append', 'Private/mix', '42'),
      ('append', 'Private/mix', '17'),
      ('append', 'Private/mix', '42'),
    ]);
    expect(directory.writes.skip(3), unorderedEquals([
      ('delete', '101', ''), ('delete', '102', ''), ('delete', '103', ''),
    ]));
    expect(directory.entries, ['104', 'reference-1', 'reference-2', 'reference-3']);
    expect(directory.entries.map((id) => directory.sources[id]), ['29', '42', '17', '42']);
    expect(find.text('Save'), findsNothing);
  });

  testWidgets('editor puts optional artwork on the left and selection between minus and drag on a phone', (tester) async {
    setScreenSize(tester, const Size(320, 640));
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    directory.entryWithArtist = '102';
    await edit(tester);
    expect(find.byType(CoverArt), findsNothing);
    final art = await enableArtwork(tester, 'Recording 17', '17');
    fixtures.expectTrackArtwork(tester, rowWithTitle('Recording 17'), 32);
    addTearDown(() => app.trackDetails.enabled.setEnabled(false));
    await app.trackDetails.enabled.setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('Soloist · Recital'), findsOneWidget);
    fixtures.expectTrackArtwork(tester, rowWithTitle('Recording 17'), 44);
    fixtures.expectTrackArtwork(tester, rowWithTitle('Recording 29'), 32);
    final controls = [art, find.text('2'), find.text('Recording 17'),
      for (final name in ['remove', 'select', 'drag']) find.byKey(ValueKey('$name-102'))];
    for (var i = 1; i < controls.length; i++) {
      expect(tester.getRect(controls[i - 1]).right, lessThanOrEqualTo(tester.getRect(controls[i]).left));
    }
    await selectTracks(tester, ['102']);
    final album = app.trackDetails.fields[TrackDetailField.album]!;
    addTearDown(() => album.setEnabled(true));
    await album.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.text('Soloist'), findsOneWidget);
    expect(tester.widget<ListTile>(rowWithTitle('Recording 17')).tileColor, isNotNull);
    expect(tester.widget<ListTile>(rowWithTitle('Recording 29')).tileColor, isNull);
    await app.trackArtwork.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.byType(CoverArt), findsNothing);
    expect(tester.widget<Checkbox>(find.byKey(const ValueKey('select-102'))).value, isTrue);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('minus on a selected row removes the group by occurrence and saves the reordered draft once', (tester) async {
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    await edit(tester);
    await selectTracks(tester, ['104', '101']);
    expect(find.byTooltip('Remove 2 selected tracks from playlist'), findsNWidgets(2));
    await removeTracks(tester, ['101']);
    expect(find.text('Remove 2 selected tracks?'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(visibleOrder(tester), directory.entries);
    expect(find.byTooltip('Remove 2 selected tracks from playlist'), findsNWidgets(2));
    expect(directory.writes, isEmpty);
    await removeTracks(tester, ['104']);
    await tap(tester, 'Remove');
    expect(find.text('Same recording'), findsOneWidget);
    expect(find.text('Recording 29'), findsNothing);
    expect(find.byKey(const ValueKey('103')), findsOneWidget);
    await moveToIndex(tester, 1, 0);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', '103,102')]);
  });

  testWidgets('minus outside a selection keeps the selection on a removal-only server', (tester) async {
    directory.actions
      ..remove(ContentDirectory.createReferenceAction)
      ..add(ContentDirectory.deletePlaylistAction);
    await edit(tester);
    await selectTracks(tester, ['101', '103']);
    await removeTracks(tester, ['102']);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Same recording'), findsNWidgets(2));
    await removeTracks(tester, ['103']);
    await tap(tester, 'Remove');
    expect(find.text('Same recording'), findsNothing);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.entries, ['104']);
  });

  testWidgets('a native save moves and removes occurrences together, including the final entry', (tester) async {
    directory.actions.add(ContentDirectory.updatePlaylistAction);
    await edit(tester);
    await removeTracks(tester, ['103']);
    expect(find.text('Same recording'), findsOneWidget);
    await moveToIndex(tester, 2, 0);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('Private/mix', '101,102,103,104', '104,101,102')]);

    await tap(tester, 'Open');
    await tap(tester, 'Edit playlist');
    await removeTracks(tester, directory.entries);
    expect(find.text('Empty playlist'), findsOneWidget);
    expect(directory.writes, hasLength(1));
    await tap(tester, 'Save');
    expect(directory.writes.last, ('Private/mix', '104,101,102', ''));
    expect(directory.entries, isEmpty);
  });

  testWidgets('standard Save retains the correct duplicate and verifies a combined move and removal', (tester) async {
    registry.source = server = makeServer(gerbera: false);
    directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.updatePlaylistAction]);
    await edit(tester);
    await removeTracks(tester, ['101']);
    await moveToIndex(tester, 1, 0);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Save');
    expect(directory.writes, [('append', 'Private/mix', '17'), ('append', 'Private/mix', '29'),
      ('delete', '104', ''), ('delete', '102', ''), ('delete', '101', '')]);
    expect(directory.entries, ['103', 'reference-1', 'reference-2']);
  });

  testWidgets('DestroyObject alone can remove one occurrence or empty a safe reference playlist', (tester) async {
    directory.actions
      ..remove(ContentDirectory.createReferenceAction)
      ..add(ContentDirectory.deletePlaylistAction);
    await edit(tester);
    expect(find.byKey(const ValueKey('drag-101')), findsNothing);
    await removeTracks(tester, ['103']);
    await tap(tester, 'Save');
    expect(directory.writes, [('delete', '103', '')]);
    expect(directory.entries, ['101', '102', '104']);
    await tap(tester, 'Open');
    await tap(tester, 'Edit playlist');
    await removeTracks(tester, directory.entries);
    await tap(tester, 'Save');
    expect(directory.entries, isEmpty);
    expect(directory.writes.skip(1), [('delete', '104', ''), ('delete', '102', ''), ('delete', '101', '')]);
  });

  for (final unsafe in ['restricted entry', 'missing refID', 'refID identifies another entry']) {
    testWidgets('standard reorder stays unavailable for $unsafe', (tester) async {
      directory.actions.add(ContentDirectory.deletePlaylistAction);
      switch (unsafe) {
        case 'restricted entry':
          directory.restrictedEntry = '103';
        case 'missing refID':
          directory.sources.remove('103');
        default:
          directory.sources['103'] = '101';
      }
      await edit(tester);
      expect(find.byKey(const ValueKey('drag-101')), findsNothing);
      expect(find.byKey(const ValueKey('remove-101')), findsNothing);
      expect(find.text('Save'), findsNothing);
      expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.delete_outline)).onPressed, isNotNull);
      expect(directory.writes, isEmpty);
    });
  }

  testWidgets('standard reorder detects a changed source under the same occurrence ID before writing', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    await edit(tester);
    await move(tester, '101', '103');
    directory.sources['103'] = '99';
    await tap(tester, 'Save');
    expect(find.textContaining('changed on the server'), findsOneWidget);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Reload');
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a server that prepends references keeps every original playlist occurrence', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.prependReferences = true;
    await edit(tester);
    final oldIds = [...directory.entries];
    await move(tester, '104', '101');
    await tap(tester, 'Save');
    expect(find.text('Reload'), findsOneWidget);
    expect(directory.writes, isNotEmpty);
    expect(directory.writes.map((write) => write.$1), everyElement('append'));
    expect(directory.entries, containsAllInOrder(oldIds));
  });

  testWidgets('a lost removal reply stops standard writes and reloads the actual occurrences', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.afterRemoval = () => throw StateError('Lost reply after removal');
    await edit(tester);
    await moveToIndex(tester, 3, 0);
    await tap(tester, 'Save');
    expect(find.text('Reload'), findsOneWidget);
    final saveButtons = tester.widgetList<TextButton>(find.widgetWithText(TextButton, 'Save'));
    expect(saveButtons.map((button) => button.onPressed), everyElement(isNull));
    expect(directory.writes.where((write) => write.$1 == 'append'), hasLength(3));
    final removed = directory.writes.where((write) => write.$1 == 'delete').single.$2;
    expect(directory.entries, isNot(contains(removed)));
    final writesBeforeReload = [...directory.writes];
    directory.afterRemoval = null;
    for (final reload in [false, true]) {
      if (reload) await tap(tester, 'Reload');
      await tap(tester, 'Intended order');
      final rows = find.descendant(of: find.byType(AlertDialog), matching: find.byType(ListTile));
      expect(tester.widgetList<ListTile>(rows).map((tile) => (tile.title as Text).data),
          ['Recording 29', 'Same recording', 'Recording 17', 'Same recording']);
      await tap(tester, 'Close');
      expect(directory.writes, writesBeforeReload);
    }
    expect(find.byKey(ValueKey(removed)), findsNothing);
    expect(tester.widget<ReorderableListView>(find.byType(ReorderableListView)).itemCount, directory.entries.length);
    expect(find.byKey(ValueKey(directory.entries.first)), findsOneWidget);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNull);
    final targetSources = [directory.entries[1], directory.entries.first, ...directory.entries.skip(2)]
        .map((id) => directory.sources[id]).toList();
    await moveToIndex(tester, 1, 0);
    await tap(tester, 'Save');
    expect(find.text('Reload'), findsNothing);
    expect(find.text('Save'), findsNothing);
    expect(directory.entries.map((id) => directory.sources[id]), targetSources);
  });

  testWidgets('reassigned child IDs after one removal stop all further destruction', (tester) async {
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    final oldIds = directory.entries.toSet();
    directory.afterRemoval = () {
      for (final id in directory.entries.where(oldIds.contains)) {
        directory.sources[id] = 'reassigned-$id';
      }
    };
    await edit(tester);
    await move(tester, '104', '101');
    await tap(tester, 'Save');
    expect(find.textContaining('save may be incomplete'), findsOneWidget);
    expect(directory.writes.where((write) => write.$1 == 'delete'), hasLength(1));
    expect(directory.entries.where(oldIds.contains), hasLength(3));
  });

  testWidgets('cancelling a draft and cancelling deletion keep the file intact', (tester) async {
    directory.actions.addAll([ContentDirectory.updatePlaylistAction, ContentDirectory.deletePlaylistAction]);
    var removed = false;
    await edit(tester, onDeleted: () => removed = true);
    await move(tester, '101', '103');
    await removeTracks(tester, ['103']);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Save')).onPressed, isNotNull);
    await tester.tap(find.byTooltip('Delete playlist'));
    await tester.pumpAndSettle();
    expect(find.textContaining('“Mix”'), findsOneWidget);
    await tap(tester, 'Cancel');
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    expect(directory.entries, ['101', '102', '103', '104']);
    expect(removed, isFalse);
  });

  testWidgets('deletion alone is available for an empty playlist and requires confirmation', (tester) async {
    directory.actions.remove('CreateReference');
    directory.actions.add(ContentDirectory.deletePlaylistAction);
    directory.entries.clear();
    var removed = false;
    await editMenu(tester, onChanged: () => removed = true);
    await tap(tester, 'Delete playlist');
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(removed, isFalse);
    await tap(tester, 'Open');
    await tap(tester, 'Delete playlist');
    await tap(tester, 'Delete');
    expect(directory.writes, [('delete', 'Private/mix', '')]);
    expect(removed, isTrue);
  });

  for (final conflict in [true, false]) {
    testWidgets('a ${conflict ? "conflict" : "lost reply"} requires a fresh read before another write', (tester) async {
      directory.actions.add(ContentDirectory.updatePlaylistAction);
      directory.writeError = conflict
          ? UpnpActionException(ContentDirectory.updatePlaylistAction, code: 800)
          : Exception('Lost reply');
      await edit(tester);
      expect(find.byTooltip('Delete playlist'), findsNothing);
      await move(tester, '101', '103');
      await removeTracks(tester, ['103']);
      await tap(tester, 'Save');
      expect(find.textContaining(conflict ? 'changed on the server' : 'Could not confirm'), findsOneWidget);
      await tap(tester, 'Save');
      directory.entries.removeLast();
      await tap(tester, 'Reload');
      expect(find.text('Same recording'), findsNWidgets(2));
      expect(find.text('Recording 17'), findsOneWidget);
      expect(find.text('Recording 29'), findsNothing);
      expect(directory.writes, hasLength(1));
    });
  }

  testWidgets('a slow read can be cancelled without starting the next page', (tester) async {
    directory.actions.add(ContentDirectory.reorderPlaylistAction);
    directory.shortPages = true;
    directory.reading = Completer<void>();
    await editMenu(tester);
    await tester.tap(find.text('Edit playlist'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byTooltip('Cancel'));
    await tester.pumpAndSettle();
    directory.reading!.complete();
    await tester.pump();
    expect(directory.browseRequests, [('Private/mix', 0)]);
    expect(directory.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unsupported order restores the original list and still allows confirmed deletion', (tester) async {
    directory.actions.addAll([ContentDirectory.reorderPlaylistAction, ContentDirectory.deletePlaylistAction]);
    directory.writeError = UpnpActionException(ContentDirectory.reorderPlaylistAction, code: 801);
    await edit(tester);
    await move(tester, '101', '103');
    await tap(tester, 'Save');
    expect(find.text('The server cannot edit this playlist format.'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(tester.getTopLeft(find.byKey(const ValueKey('101'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('102'))).dy));
    directory.writeError = null;
    await tester.tap(find.byTooltip('Delete playlist'));
    await tester.pumpAndSettle();
    expect(directory.writes, hasLength(1));
    await tap(tester, 'Delete');
    expect(directory.writes.last, ('delete', 'Private/mix', ''));
  });

  testWidgets('rename pre-fills the title and sends only a confirmed change to the selected playlist', (tester) async {
    directory.actions.add(ContentDirectory.renamePlaylistAction);
    var changed = 0;
    await editMenu(tester, onChanged: () => changed++);
    await tap(tester, 'Rename playlist…');
    final field = find.byType(TextFormField);
    final apply = find.widgetWithText(FilledButton, 'Rename');
    expect(tester.widget<TextFormField>(field).initialValue, 'Mix');
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    await tester.enterText(field, '  ');
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(changed, 0);

    await tap(tester, 'Open');
    await tap(tester, 'Rename playlist…');
    await tester.enterText(field, 'Taken');
    await tester.pump();
    directory.writeError = UpnpActionException(ContentDirectory.renamePlaylistAction, code: 703);
    await tap(tester, 'Rename');
    expect(find.textContaining('already in use'), findsOneWidget);
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    directory.writeError = null;
    await tester.enterText(field, '  Hörprobe & Gäste  ');
    await tester.pump();
    await tap(tester, 'Rename');
    expect(directory.writes, [('Private/mix', 'Mix', 'Taken'), ('Private/mix', 'Mix', 'Hörprobe & Gäste')]);
    expect(changed, 1);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a stale title refreshes the playlist without replaying the rename', (tester) async {
    directory.actions.add(ContentDirectory.renamePlaylistAction);
    directory.writeError = UpnpActionException(ContentDirectory.renamePlaylistAction, code: 702);
    var changed = false;
    await editMenu(tester, onChanged: () => changed = true);
    await tap(tester, 'Rename playlist…');
    await tester.enterText(find.byType(TextFormField), 'Next');
    await tester.pump();
    await tap(tester, 'Rename');
    expect(directory.writes, [('Private/mix', 'Mix', 'Next')]);
    expect(changed, isTrue);
    expect(find.textContaining('name changed on the server'), findsOneWidget);
  });

  testWidgets('move requires another folder and refreshes both folders after one native write', (tester) async {
    directory.emptyFolder = 'Party';
    final changed = <String>[];
    for (final folder in ['Private', 'Party']) {
      final subscription = server.changesToPlaylistFolder(folder).listen((_) => changed.add(folder));
      addTearDown(subscription.cancel);
    }
    await openMove(tester);
    expect(playlistName(), findsNothing);
    await tap(tester, 'Private');
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Move here')).onPressed, isNull);
    await tap(tester, 'Up one level', tooltip: true);
    await tap(tester, 'Party');
    await tap(tester, 'Move here');
    expect(directory.writes, [('Private/mix', 'Party', '')]);
    expect(changed, unorderedEquals(['Private', 'Party']));
    expect(app.lastPlaylistDestination(server)?.playlist, 'Party/moved');
    expect(find.text('Moved “Mix” to “Party”'), findsOneWidget);
  });

  testWidgets('only an explicit overwrite replaces the exact namesake on a later page', (tester) async {
    directory.shortPages = true;
    directory.folderContents['Party'] = _playlistXml('Party/first', title: 'Other') + _playlistXml('Party/mix');
    await openMove(tester);
    await tap(tester, 'Party');
    await tap(tester, 'Move here');
    expect(find.textContaining('PC Directory / Party'), findsOneWidget);
    expect(directory.writes, isEmpty);
    final cancel = find.widgetWithText(TextButton, 'Cancel').hitTestable();
    expect(tester.widget<TextButton>(cancel).autofocus, isTrue);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    expect(app.lastPlaylistDestination(server), isNull);
    directory.folderContents['Party'] = _playlistXml('Party/changed');
    await tap(tester, 'Move here');
    await tap(tester, 'Overwrite');
    expect(directory.writes, [('Private/mix', 'Party', 'Party/changed')]);
  });

  testWidgets('an unsafe namesake or disabled preference prevents a move', (tester) async {
    directory.folderContents['Party'] = _playlistXml('Party/mix', restricted: true);
    await openMove(tester);
    await tap(tester, 'Party');
    await tap(tester, 'Move here');
    expect(find.textContaining('Could not verify'), findsOneWidget);
    expect(find.text('Overwrite'), findsNothing);
    directory.folderContents.remove('Party');
    await tap(tester, 'Move here');
    await app.serverPlaylists.setEnabled(false);
    await tap(tester, 'Overwrite');
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(app.lastPlaylistDestination(server), isNull);
  });

  for (final code in [402, 800]) {
    testWidgets('a refused move from a virtual view ($code) never retries or deletes the target', (tester) async {
      directory.writeError = UpnpActionException(ContentDirectory.movePlaylistAction, code: code);
      await openMove(tester, id: 'virtual/mix');
      await tap(tester, 'Party');
      await tap(tester, 'Move here');
      await tap(tester, 'Overwrite');
      expect(directory.writes, [('virtual/mix', 'Party', 'Party/mix')]);
      expect(find.textContaining(code == 402 ? 'different writable folder' : 'changed on the server'), findsOneWidget);
      expect(app.lastPlaylistDestination(server), isNull);
    });
  }

  testWidgets('only Gerbera can offer its native move action', (tester) async {
    directory.actions.add(ContentDirectory.movePlaylistAction);
    await editMenu(tester, target: makeServer(gerbera: false));
    expect(find.text('Move playlist…'), findsNothing);
  });

  for (final access in ['writable', 'restricted playlist', 'read-only account', 'rename only', 'ordinary proxy',
    'favorites', 'other home control', 'other origin SCPD']) {
    testWidgets('playlist actions through a paired home: $access', (tester) async {
      directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.renamePlaylistAction,
        ContentDirectory.movePlaylistAction]);
      if (access == 'read-only account') directory.actions.clear();
      if (access == 'rename only') directory.actions.remove(ContentDirectory.deletePlaylistAction);
      final calls = <String>[];
      final target = await discoverHomeServer(subsonic: access != 'ordinary proxy', calls: calls,
          control: access == 'other home control' ? '/h/other/u/127.0.0.1:7445/d/music/ctl/cds' : 'ctl/cds',
          scpd: access == 'other origin SCPD' ? 'http://127.0.0.1:9999/h/home/u/127.0.0.1:7445/d/music/cds.xml' : 'cds.xml');
      await editMenu(tester, target: target, id: access == 'favorites' ? 'starred' : 'playlist/mix',
          parent: 'playlists', restricted: access == 'restricted playlist');
      final writable = access == 'writable';
      expect(find.text('Edit playlist'), writable ? findsOneWidget : findsNothing);
      expect(find.text('Delete playlist'), writable ? findsOneWidget : findsNothing);
      expect(find.text('Rename playlist…'), writable || access == 'rename only' ? findsOneWidget : findsNothing);
      expect(find.text('Move playlist…'), findsNothing);
      expect(calls, ['writable', 'read-only account', 'rename only'].contains(access) ? ['SCPD'] : isEmpty);
      if (writable) {
        await tap(tester, 'Edit playlist');
        await removeTracks(tester, ['103']);
        expect(find.text('Same recording'), findsOneWidget);
        await tester.tap(find.byTooltip('Cancel'));
        await tester.pumpAndSettle();
        expect(calls, ['SCPD', 'Browse']);
        await tap(tester, 'Open');
        await tap(tester, 'Rename playlist…');
        await tester.enterText(find.byType(TextFormField), 'Evening');
        await tester.pump();
        await tap(tester, 'Rename');
        await tap(tester, 'Open');
        await tap(tester, 'Delete playlist');
        expect(calls, ['SCPD', 'Browse', 'UpdateObject']);
        await tap(tester, 'Delete');
        expect(calls, ['SCPD', 'Browse', 'UpdateObject', 'DestroyObject']);
      }
    });
  }

  for (final blocked in ['off', 'restricted', 'home', 'via', 'public', 'unsupported']) {
    testWidgets('playlist editor stays hidden for $blocked', (tester) async {
      if (blocked == 'public') directory = _Directory(host: 'player.example.org');
      if (blocked != 'unsupported') {
        directory.actions.addAll([ContentDirectory.deletePlaylistAction, ContentDirectory.renamePlaylistAction,
          ContentDirectory.movePlaylistAction]);
      }
      final target = MediaServer(server.device, directory,
          homeId: blocked == 'home' ? 'remote' : null, via: blocked == 'via' ? 'remote' : null);
      await editMenu(tester, target: target, optIn: blocked != 'off', restricted: blocked == 'restricted');
      expect(find.text('Edit playlist'), findsNothing);
      expect(find.text('Delete playlist'), findsNothing);
      expect(find.text('Rename playlist…'), findsNothing);
      expect(find.text('Move playlist…'), findsNothing);
      expect(directory.probes, blocked == 'unsupported' ? 1 : 0);
    });
  }

  testWidgets('search results follow the artwork switch without losing the selected tracks', (tester) async {
    await trackList(tester, search: true);
    final art = await enableArtwork(tester, 'Song A', '17');
    await tap(tester, 'Select tracks');
    await tap(tester, 'Song A');
    await app.trackArtwork.setEnabled(false);
    await tester.pumpAndSettle();
    expect(art, findsNothing);
    expect(find.text('1 selected'), findsOneWidget);
    expect(tester.widget<ListTile>(rowWithTitle('Song A')).tileColor, isNotNull);
  });

  for (final search in [false, true]) {
    testWidgets('sweeping tracks restores checks on reversal and cancellation (search: $search)', (tester) async {
      await trackList(tester, search: search);
      await tap(tester, 'Select tracks');
      final songs = find.byType(ItemTile).evaluate().map((e) => (e.widget as ItemTile).item)
          .where((item) => item.isAudio).map((item) => item.title).toList();
      expect(songs, hasLength(3));
      await tap(tester, songs.last);
      final first = rowWithTitle(songs.first);
      final gesture = await hold(tester, find.descendant(of: first, matching: find.byType(Checkbox)));
      expect(find.text('2 selected'), findsOneWidget);
      await gesture.moveTo(tester.getCenter(rowWithTitle(search ? songs.last : 'Film')));
      await tester.pump();
      expect(find.text('3 selected'), findsOneWidget);
      await gesture.moveTo(tester.getCenter(first));
      await tester.pump();
      expect(find.text('2 selected'), findsOneWidget);
      expect(tester.widget<ListTile>(rowWithTitle(songs.last)).tileColor, isNotNull);
      await gesture.cancel();
      await tester.pumpAndSettle();
      expect(find.text('1 selected'), findsOneWidget);
      final clear = await hold(tester, find.text(songs.last));
      await clear.moveTo(tester.getCenter(first));
      await clear.up();
      await tester.pumpAndSettle();
      expect(find.text('0 selected'), findsOneWidget);
      expect(directory.writes, isEmpty);
    });
  }

  testWidgets('track info offers server playlists only after opt-in and advertised support', (tester) async {
    await app.serverPlaylists.setEnabled(false);
    await launch(tester, (context) => showTrackInfo(context, track));
    expect(find.text('Add to server playlist'), findsNothing);
    expect(directory.probes, 0);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();

    await app.serverPlaylists.setEnabled(true);
    directory.actions.remove('CreateReference');
    await tap(tester, 'Open');
    expect(find.text('Add to server playlist'), findsNothing);
    expect(directory.probes, isPositive);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();

    directory.actions.add('CreateReference');
    await tap(tester, 'Open');
    await tap(tester, 'Add to server playlist');
    await tap(tester, 'Party');
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Party/mix', '42')]);
  });

  for (final brightness in Brightness.values) {
    testWidgets('checked tracks keep readable text and only tint their own row in $brightness', (tester) async {
      await app.trackDetails.enabled.setEnabled(true);
      addTearDown(() => app.trackDetails.enabled.setEnabled(false));
      await trackList(tester, brightness: brightness);
      await tap(tester, 'Select tracks');
      final row = rowWithTitle('Song M');
      final check = find.descendant(of: row, matching: find.byType(Checkbox));
      // The play icon uses a glyph on its own dark overlay, not on the row tint.
      final labels = find.descendant(of: row, matching: find.byType(Text));
      List<Color> textColors() => tester.widgetList<RichText>(
          find.descendant(of: labels, matching: find.byType(RichText)))
          .where((text) => text.text.toPlainText().isNotEmpty)
          .map((text) => text.text.style!.color!).toList();
      final original = textColors();
      expect(original.length, greaterThanOrEqualTo(2));
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(check).value, isTrue);
      final tint = tester.widget<ListTile>(row).tileColor!;
      expect(tint.a, allOf(greaterThan(0), lessThan(1)));
      expect(tester.widget<ListTile>(rowWithTitle('Song A')).tileColor, isNull);
      expect(textColors(), original);
      final surface = Theme.of(tester.element(row)).scaffoldBackgroundColor;
      final background = Color.alphaBlend(tint, surface);
      void expectContrast(Color ink, Color paper) {
        final a = ink.computeLuminance() + 0.05;
        final b = paper.computeLuminance() + 0.05;
        expect(a > b ? a / b : b / a, greaterThanOrEqualTo(4.5));
      }
      void expectReadable() {
        for (final color in textColors()) {
          expectContrast(color, background);
        }
      }
      expectReadable();
      tester.binding.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final current = tester.widget<ItemTile>(find.widgetWithText(ItemTile, 'Song M')).item;
      addTearDown(() => app.player.loadTracks(const []));
      app.player.loadTracks([current]);
      app.player.report(0);
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(row).tileColor, tint);
      expect(tester.widget<Checkbox>(check).value, isTrue);
      final marker = find.byType(PlayingBars);
      final icon = tester.widget<Icon>(find.descendant(of: marker, matching: find.byIcon(Icons.play_arrow_rounded)));
      final box = tester.widget<DecoratedBox>(find.descendant(of: marker, matching: find.byType(DecoratedBox)));
      final overlay = (box.decoration as BoxDecoration).color!;
      expectContrast(icon.color!, Color.alphaBlend(overlay, Colors.white));
      expectReadable();
      app.player.report(0, playing: false);
      await tester.pumpAndSettle();
      expect(find.descendant(of: marker, matching: find.byIcon(Icons.pause_rounded)), findsOneWidget);
      expect(tester.widget<ListTile>(row).tileColor, tint);
      app.player.loadTracks(const []);
      await tester.pumpAndSettle();
      expect(marker, findsNothing);
      await tap(tester, 'Song M');
      expect(tester.widget<Checkbox>(check).value, isFalse);
      expect(tester.widget<ListTile>(row).tileColor, isNull);
    });
  }

  for (final search in [false, true]) {
    testWidgets('batch append from ${search ? "Navidrome search" : "Gerbera browse"} uses displayed order', (tester) async {
      if (search) {
        server = makeServer(gerbera: false, subsonic: true);
        directory.folderContents['0'] = directory._folderXml('playlists', '0', 'Playlists', writable: true);
      }
      await trackList(tester, search: search);
      await tap(tester, 'Select tracks');
      if (!search) {
        final film = find.descendant(of: find.widgetWithText(ItemTile, 'Film'), matching: find.byType(Checkbox));
        expect(tester.widget<Checkbox>(film).onChanged, isNull);
      }
      await tap(tester, 'Song M');
      await tap(tester, 'Song Z');
      expect(find.text('2 selected'), findsOneWidget);
      await tap(tester, 'Add to playlist');
      await tap(tester, 'Cancel');
      expect(find.text('2 selected'), findsOneWidget);
      expect(tester.widget<ListTile>(rowWithTitle('Song M')).tileColor, isNotNull);
      expect(directory.writes, isEmpty);
      await tap(tester, 'Add to playlist');
      expect(find.text('2 tracks selected'), findsOneWidget);
      if (search) {
        expect(find.text('Destination folder'), findsNothing);
        await tap(tester, 'New');
        await tester.enterText(find.byType(TextFormField), 'Road');
        await tester.pump();
        await tap(tester, 'Create and add');
        expect(directory.writes, [('create', 'playlists', 'Road'), ('append', 'playlists/new', '42'),
          ('append', 'playlists/new', '29')]);
      } else {
        await tap(tester, 'Private');
        await choosePlaylist(tester, 'Mix');
        await tap(tester, 'Add');
        expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/mix', '29')]);
      }
      expect(find.text('Select tracks'), findsOneWidget);
      expect(find.byType(Checkbox), findsNothing);
    });
  }

  testWidgets('batch append preserves only unsent tracks after a lost reply', (tester) async {
    directory.lostAppendReply = '17';
    await trackList(tester);
    await tap(tester, 'Select tracks');
    for (final title in ['Song M', 'Song A', 'Song Z']) {
      await tap(tester, title);
    }
    await tap(tester, 'Add to playlist');
    await tap(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(find.textContaining('Confirmed 1 of 3 tracks in “Mix”. Check whether “Song A”'), findsOneWidget);
    expect(find.text('1 selected'), findsOneWidget);
    expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/mix', '17')]);
    await tap(tester, 'Add to playlist');
    expectSelection(tester, 'Private/mix');
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/mix', '17'),
      ('append', 'Private/mix', '29')]);
    expect(find.text('Select tracks'), findsOneWidget);
  });

  testWidgets('batch selection requires opt-in and CreateReference on the displayed server', (tester) async {
    await app.serverPlaylists.setEnabled(false);
    await trackList(tester);
    expect(find.text('Select tracks'), findsNothing);
    expect(directory.probes, 0);
    directory.actions.remove('CreateReference');
    await app.serverPlaylists.setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('Select tracks'), findsNothing);
    expect(directory.probes, isPositive);
    expect(directory.writes, isEmpty);
  });

  testWidgets('changing folders clears the selection and adds only to the confirmed Mix', (tester) async {
    await open(tester, 'Party');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Up one level', tooltip: true);
    await tap(tester, 'Private');
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    expect(find.text('Added “Track” to “Mix”'), findsOneWidget);
    directory.folderContents['Private'] = _playlistXml('Private/other') + _playlistXml('Private/mix');
    await app.prefs.reload();
    await tap(tester, 'Open');
    expect(breadcrumb('Private'), findsOneWidget);
    expectSelection(tester, 'Private/mix');
    expect(enteredName(tester), 'Mix');
    await tap(tester, 'Up one level', tooltip: true);
    await tap(tester, 'Party');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Cancel');
    await tap(tester, 'Open');
    expectSelection(tester, 'Private/mix');
    expect(directory.writes, hasLength(1));
    await tap(tester, 'Cancel');

    server = makeServer(gerbera: true, udn: 'uuid:other');
    await tap(tester, 'Open');
    expect(find.byType(AlertDialog), findsNothing);
    track = sourceTrack(server);
    await tap(tester, 'Open');
    expect(find.text('Select a folder'), findsOneWidget);
    expectSelection(tester, null);
  });

  for (final (change, contents, eligible) in [
    ('deleted playlist', {'Private': ''}, null),
    ('restricted playlist', {'Private': _playlistXml('Private/mix', restricted: true)}, null),
    ('different playlist parent', {'Private': _playlistXml('Private/mix', parent: 'Party')}, null),
    ('renamed playlist', {'Private': _playlistXml('Private/mix', title: 'Renamed')}, 'Private/mix'),
    ('moved playlist with a same-title replacement', {
      'Private': _playlistXml('Private/new'),
      'Party': _playlistXml('Private/mix', parent: 'Party'),
    }, 'Private/new'),
  ]) {
    testWidgets('a $change keeps the confirmed folder and offers its writable playlists', (tester) async {
      await rememberMix(tester);
      directory.folderContents.addAll(contents);
      directory.shortPages = true;
      directory.folderContents['Private'] = _playlistXml('Private/first', title: 'First') +
          contents['Private']! + _playlistXml('Private/last', title: 'Last');
      await tap(tester, 'Open');
      expect(breadcrumb('Private'), findsOneWidget);
      expectSelection(tester, null);
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNotNull);
      expect(enteredName(tester), isEmpty);
      expect(destinations(tester).map((row) => row.key),
          [const ValueKey('Private/first'), if (eligible != null) ValueKey(eligible), const ValueKey('Private/last')]);
      expect(directory.writes, hasLength(1));
      await choosePlaylist(tester, 'Last');
      await tap(tester, 'Add');
      expect(directory.writes, [('append', 'Private/mix', '42'), ('append', 'Private/last', '42')]);
    });
  }

  testWidgets('a remembered folder that becomes empty still offers playlist creation', (tester) async {
    await rememberMix(tester);
    directory.emptyFolder = 'Private';
    await tap(tester, 'Open');
    expect(breadcrumb('Private'), findsOneWidget);
    expect(find.text('No writable playlists here'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    await tap(tester, 'New');
    expect(find.byType(TextFormField), findsOneWidget);
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  for (final (change, update) in <(String, void Function())>[
    ('deleted folder', () => directory.folderContents['pc'] = directory._folderXml('Party', 'pc', 'Party')),
    ('replacement folder with the same name', () =>
        directory.folderContents['pc'] = directory._folderXml('replacement', 'pc', 'Private', writable: true)),
    ('renamed folder', () => directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Renamed')),
    ('restricted folder', () =>
        directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Private', writable: false)),
    ('different folder parent', () =>
        directory.folderContents['pc'] = directory._folderXml('Private', 'Other', 'Private')),
    ('moved folder', () {
      directory.folderContents['pc'] = directory._folderXml('Music', 'pc', 'Music');
      directory.folderContents['Music'] = directory._folderXml('Private', 'Music', 'Private');
    }),
    ('renamed ancestor', () => directory.folderContents['0'] = directory._folderXml('pc', '0', 'Renamed')),
  ]) {
    testWidgets('a $change leaves both destination fields empty', (tester) async {
      await rememberMix(tester);
      update();
      await tap(tester, 'Open');
      expect(find.text('Select a folder'), findsOneWidget);
      expectSelection(tester, null);
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
      expect(directory.writes, hasLength(1));
    });
  }

  testWidgets('an older preference without ancestor titles leaves both fields empty', (tester) async {
    await app.prefs.setStringList('playlistDestination./uuid%3Atest', ['Private', 'Mix', 'Private/mix', 'pc', 'Private']);
    await open(tester, 'Private');
    expectSelection(tester, null);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    await tap(tester, 'Open');
    expect(breadcrumb('Private'), findsOneWidget);
    expectSelection(tester, 'Private/mix');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  testWidgets('leaving a remembered folder while it loads keeps the newly opened folder', (tester) async {
    await rememberMix(tester);
    directory.readingFolder = 'Private';
    directory.reading = Completer<void>();
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(breadcrumb('Private'), findsOneWidget);
    await tester.tap(find.byTooltip('Up one level'));
    await tester.pump();
    await tester.tap(rowWithTitle('Party'));
    await tester.pump();
    directory.reading!.complete();
    await tester.pumpAndSettle();
    expect(breadcrumb('Party'), findsOneWidget);
    expectSelection(tester, null);
    expect(directory.writes, hasLength(1));
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'Party/mix', '42'));
  });

  testWidgets('a pending append keeps its dialog open until the server replies', (tester) async {
    directory.appending = Completer<void>();
    await open(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tester.tap(find.text('Add'));
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Cancel')).onPressed, isNull);
    await tester.tapAt(const Offset(1, 1));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    directory.appending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Added “Track” to “Mix”'), findsOneWidget);
  });

  testWidgets('only writable folders are offered directly, including an empty target', (tester) async {
    directory.shortPages = true;
    directory.emptyFolder = 'Party';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(rowWithTitle('Party'), findsOneWidget);
    expect(rowWithTitle('Private'), findsOneWidget);
    for (final hidden in ['Server', 'Music', 'PC Directory']) {
      expect(rowWithTitle(hidden), findsNothing);
    }
    await tap(tester, 'Party');
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNotNull);
    await tap(tester, 'Up one level', tooltip: true);
    await tap(tester, 'Private');
    await tap(tester, 'Load more');
    await choosePlaylist(tester, 'More songs');
    await tap(tester, 'Add');
    expect(directory.browseRequests, contains(('Private', 1)));
    expect(directory.writes, [('append', 'Private/more', '42')]);
    directory.browseRequests.clear();
    await tap(tester, 'Open');
    expectSelection(tester, 'Private/more');
    expect(directory.browseRequests, contains(('Private', 1)));
    expect(directory.writes, hasLength(1));
  });

  testWidgets('the only writable Gerbera folder opens without selecting or remembering a playlist', (tester) async {
    directory.folderContents['0'] = directory._folderXml('1', '0', 'PC Directory');
    directory.folderContents['1'] = directory._folderXml('Private', '1', 'Private');
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('PC Directory'), findsOneWidget);
    expect(breadcrumb('PC Directory'), findsNothing);
    expect(breadcrumb('Private'), findsOneWidget);
    expectSelection(tester, null);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNotNull);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Up one level', tooltip: true);
    expect(find.text('Select a folder'), findsOneWidget);
    expect(rowWithTitle('Private'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(app.lastPlaylistDestination(server), isNull);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a second writable folder below a read-only branch prevents automatic selection', (tester) async {
    directory.shortPages = true;
    directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Private');
    directory.folderContents['Private'] = _playlistXml('Private/mix') +
        directory._folderXml('Music', 'Private', 'Music');
    directory.folderContents['Music'] = directory._folderXml('Empty', 'Music', 'Empty');
    await open(tester, 'Private');
    expect(rowWithTitle('Empty'), findsOneWidget);
    expect(directory.writes, isEmpty);
  });

  testWidgets('a Gerbera server with no writable folder leaves the destination empty', (tester) async {
    directory.folderContents['pc'] = '';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('Select a folder'), findsOneWidget);
    expect(find.text('No writable destination folders.'), findsOneWidget);
    expectSelection(tester, null);
  });

  testWidgets('an entirely writable tree opens each level through to an empty leaf', (tester) async {
    directory.wholeTreeWritable = true;
    await open(tester, 'Server');
    expect(directory.browseRequests, isNot(contains(('Music', 0))));
    expect(rowWithTitle('Empty'), findsNothing);
    await tap(tester, 'PC Directory');
    await tap(tester, 'Music');
    await tap(tester, 'Empty');
    for (final part in ['Server', 'PC Directory', 'Music', 'Empty']) {
      expect(breadcrumb(part), findsOneWidget);
    }
    await tap(tester, 'Up one level', tooltip: true);
    expect(rowWithTitle('Empty'), findsOneWidget);
    expect(rowWithTitle('Party'), findsNothing);
    await tap(tester, 'Empty');
    await tap(tester, 'New');
    await tester.enterText(find.byType(TextField), 'Deep');
    await tester.pump();
    await tap(tester, 'Create and add');
    expect(directory.writes, [('create', 'Empty', 'Deep'), ('append', 'Empty/new', '42')]);
    await tap(tester, 'Open');
    expect(breadcrumb('Empty'), findsOneWidget);
    expectSelection(tester, 'Empty/new');
    expect(directory.writes, hasLength(2));
  });

  testWidgets('jumping to an ancestor or the root records a single step in folder history', (tester) async {
    directory.folderContents['Private'] = directory._folderXml('demos', 'Private', 'Demos', writable: true);
    directory.folderContents['demos'] = directory._folderXml('live', 'demos', 'Live', writable: true);
    await open(tester, 'Private');
    await tap(tester, 'Demos');
    await tap(tester, 'Live');
    expect(breadcrumb('PC Directory'), findsNothing);
    await tap(tester, 'Private');
    expect(rowWithTitle('Demos'), findsOneWidget);
    expect(breadcrumb('Live'), findsNothing);
    await tap(tester, 'Back', tooltip: true);
    expect(breadcrumb('Live'), findsOneWidget);
    await tap(tester, 'Forward', tooltip: true);
    expect(rowWithTitle('Demos'), findsOneWidget);
    await tap(tester, 'Select a folder', tooltip: true);
    expect(rowWithTitle('Party'), findsOneWidget);
    await tap(tester, 'Back', tooltip: true);
    expect(rowWithTitle('Demos'), findsOneWidget);
    await tap(tester, 'Demos');
    final forward = find.byWidgetPredicate((widget) => widget is IconButton && widget.tooltip == 'Forward');
    expect(tester.widget<IconButton>(forward).onPressed, isNull);
    expect(directory.writes, isEmpty);
  });

  for (final size in const [Size(375, 667), Size(768, 1024)]) {
    testWidgets('folders and playlists scroll together to the last destination at $size', (tester) async {
      setScreenSize(tester, size);
      directory.folderContents['Private'] = [
        for (var i = 1; i <= 6; i++) directory._folderXml('f$i', 'Private', 'Folder $i', writable: true),
        for (var i = 1; i <= 6; i++) _playlistXml('Private/p$i', title: 'Playlist $i'),
      ].join();
      await open(tester, 'Private');
      final list = find.descendant(of: find.byType(AlertDialog), matching: find.byType(ListView));
      final scrollable = find.descendant(of: list, matching: find.byType(Scrollable));
      expect(list, findsOneWidget);
      expect(rowWithTitle('Folder 1').hitTestable(), findsOneWidget);
      expect(rowWithTitle('Folder 4').hitTestable(), findsNothing);
      final last = rowWithTitle('Playlist 6');
      expect(last.hitTestable(), findsNothing);
      await tester.scrollUntilVisible(last, 140, scrollable: scrollable);
      await tester.pumpAndSettle();
      expect(rowWithTitle('Folder 1').hitTestable(), findsNothing);
      expect(last.hitTestable(), findsOneWidget);
      await choosePlaylist(tester, 'Playlist 6');
      expect(enteredName(tester), 'Playlist 6');
      await tap(tester, 'Add');
      expect(directory.writes, [('append', 'Private/p6', '42')]);
      await tap(tester, 'Open');
      expect(last.hitTestable(), findsOneWidget);
      expectSelection(tester, 'Private/p6');
      expect(enteredName(tester), 'Playlist 6');
    });
  }

  testWidgets('a failed destination search retains the writable folders and can retry', (tester) async {
    directory.folderContents['pc'] = directory._folderXml('Private', 'pc', 'Private') +
        directory._folderXml('Music', 'pc', 'Music');
    directory.browseFailure = 'Music';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('Could not load all destination folders.'), findsOneWidget);
    expect(find.text('Select a folder'), findsOneWidget);
    expect(rowWithTitle('Private'), findsOneWidget);
    directory.browseFailure = null;
    directory.folderContents['Music'] = directory._folderXml('Party', 'Music', 'Party');
    await tap(tester, 'Retry folders');
    expect(find.text('Retry folders'), findsNothing);
    await tap(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
  });

  testWidgets('the flat Subsonic collection accepts new and existing playlists without a folder choice', (tester) async {
    server = makeServer(gerbera: false, subsonic: true);
    directory.folderContents['0'] = directory._folderXml('playlists', '0', 'Playlists', writable: true);
    directory.folderContents['playlists'] = '';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('Destination folder'), findsNothing);
    expect(find.text('New folder'), findsNothing);
    for (final tooltip in ['Select a folder', 'Up one level', 'Back', 'Forward']) {
      expect(find.byTooltip(tooltip), findsNothing);
    }
    await tester.enterText(playlistName(), 'Car');
    await tester.pump();
    await tap(tester, 'Create and add');
    expect(directory.writes, [('create', 'playlists', 'Car'), ('append', 'playlists/new', '42')]);
    await tap(tester, 'Open');
    expectSelection(tester, 'playlists/new');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'playlists/new', '42'));
    expect(directory.browseRequests.map((r) => r.$1).toSet(), {'playlists'});
  });

  testWidgets('creates a folder on the server and saves a playlist in that folder', (tester) async {
    directory.folderCreation.add('Private');
    await open(tester, 'Private');
    await nameNewFolder(tester, 'Concerts');
    await tester.tap(find.text('Cancel').hitTestable());
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    await nameNewFolder(tester, 'Concerts');
    await tap(tester, 'Create');
    expect(directory.writes, [('mkdir', 'Private', 'Concerts')]);
    expect(breadcrumb('Private'), findsOneWidget);
    expect(breadcrumb('Concerts'), findsOneWidget);
    await tap(tester, 'Up one level', tooltip: true);
    await tap(tester, 'Concerts');
    await tap(tester, 'New');
    await tester.enterText(find.byType(TextField), 'Friday');
    await tester.pump();
    await tap(tester, 'Create and add');
    expect(directory.writes, [
      ('mkdir', 'Private', 'Concerts'), ('create', 'folder-1', 'Friday'), ('append', 'folder-1/new', '42'),
    ]);
  });

  for (final createAction in [false, true]) {
    testWidgets('a folder cannot be created without ${createAction ? "the folder class" : "CreateObject"}', (tester) async {
      if (!createAction) {
        directory.actions.remove('CreateObject');
        directory.folderCreation.add('Private');
      }
      await open(tester, 'Private');
      final action = find.text('New folder').hitTestable();
      if (action.evaluate().isNotEmpty) {
        await tester.tap(action);
        await tester.pumpAndSettle();
      }
      expect(find.text('Folder name'), findsNothing);
      expect(directory.writes, isEmpty);
    });
  }

  testWidgets('a refused folder creation keeps the parent and its playlists', (tester) async {
    directory.folderCreation.add('Private');
    directory.writeError = UpnpActionException('CreateObject', code: 713);
    await open(tester, 'Private');
    await nameNewFolder(tester, 'Concerts');
    await tap(tester, 'Create');
    expect(directory.writes, [('mkdir', 'Private', 'Concerts')]);
    expect(rowWithTitle('Concerts'), findsNothing);
    expect(breadcrumb('Private'), findsOneWidget);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'Private/mix', '42'));
  });

  testWidgets('going up after a folder fails leaves its error behind', (tester) async {
    directory.browseFailure = 'Party';
    await open(tester, 'Party');
    expect(find.text('Could not load this folder.'), findsOneWidget);
    await tap(tester, 'Up one level', tooltip: true);
    expect(find.text('Could not load this folder.'), findsNothing);
    await tap(tester, 'Private');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
  });

  testWidgets('equally named writable destinations show their parents and keep separate playlists', (tester) async {
    directory.folderContents.addAll({
      'pc': directory._folderXml('a', 'pc', 'Studio') + directory._folderXml('b', 'pc', 'Home'),
      'a': directory._folderXml('studioMixes', 'a', 'Mixes', writable: true),
      'b': directory._folderXml('homeMixes', 'b', 'Mixes', writable: true),
      'studioMixes': _playlistXml('studioMixes/mix'), 'homeMixes': _playlistXml('homeMixes/mix'),
    });
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    final namesakes = rowWithTitle('Mixes');
    expect(namesakes, findsNWidgets(2));
    expect(find.descendant(of: namesakes, matching: find.textContaining('Studio')), findsOneWidget);
    final home = find.descendant(of: namesakes, matching: find.textContaining('Home'));
    await tester.tap(home);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(breadcrumb('Home'), findsNothing);
    expect(breadcrumb('Mixes'), findsOneWidget);
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'homeMixes/mix', '42')]);
  });

  testWidgets('append-only targets require an unrestricted folder and a directly writable playlist', (tester) async {
    directory.actions.remove('CreateObject');
    directory.emptyFolder = 'Party';
    await launch(tester, (context) => showPlaylistPicker(context, server, track));
    expect(find.text('PC Directory'), findsOneWidget);
    expect(breadcrumb('PC Directory'), findsNothing);
    expect(breadcrumb('Private'), findsOneWidget);
    await tap(tester, 'Up one level', tooltip: true);
    expect(rowWithTitle('Private'), findsOneWidget);
    expect(rowWithTitle('Party'), findsNothing);
    expect(rowWithTitle('Music'), findsNothing);
    await tap(tester, 'Private');
    expectSelection(tester, null);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
    expect(find.text('Choose an existing playlist in this folder.'), findsOneWidget);
    await choosePlaylist(tester, 'Mix');
    expect(directory.writes, isEmpty);
    await tap(tester, 'Add');
    expect(directory.writes, [('append', 'Private/mix', '42')]);
    directory.folderContents['Private'] = _playlistXml('Private/new', title: 'Replacement');
    await tap(tester, 'Open');
    expect(breadcrumb('Private'), findsOneWidget);
    expectSelection(tester, null);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'New')).onPressed, isNull);
    await choosePlaylist(tester, 'Replacement');
    await tap(tester, 'Add');
    expect(directory.writes.last, ('append', 'Private/new', '42'));
  });

  testWidgets('editing a selected name creates a new playlist without changing the existing one', (tester) async {
    await open(tester, 'Party');
    expect(enteredName(tester), isEmpty);
    await choosePlaylist(tester, 'Mix');
    expect(enteredName(tester), 'Mix');
    await tester.enterText(playlistName(), 'Night');
    await tester.pump();
    expectSelection(tester, null);
    expect(directory.writes, isEmpty);
    await tap(tester, 'Create and add');
    expect(directory.writes, [('create', 'Party', 'Night'), ('append', 'Party/new', '42')]);
  });

  testWidgets('cancelling the new playlist on a phone leaves the server untouched', (tester) async {
    setScreenSize(tester, const Size(375, 667));
    await open(tester, 'Party');
    await choosePlaylist(tester, 'Mix');
    await tap(tester, 'New');
    expectSelection(tester, null);
    expect(enteredName(tester), isEmpty);
    expect(tester.testTextInput.isVisible, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Create and add')).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'Night');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(directory.writes, isEmpty);
    await tap(tester, 'Cancel');
    expect(directory.writes, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final refuseAppend in [false, true]) {
    testWidgets('creates in the chosen folder then reports append ${refuseAppend ? 'failure' : 'success'}', (
      tester,
    ) async {
      directory.refuseAppend = refuseAppend;
      await open(tester, 'Party');
      await tap(tester, 'New');
      await tester.enterText(find.byType(TextField), ' Late Night ');
      await tester.pump();
      expect(directory.writes, isEmpty);
      await tap(tester, 'Create and add');
      expect(directory.writes, [('create', 'Party', 'Late Night'), ('append', 'Party/new', '42')]);
      if (refuseAppend) {
        expect(app.lastPlaylistDestination(server), isNull);
        expect(find.textContaining('Created “Late Night”'), findsOneWidget);
        expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      } else {
        expect(find.text('Added “Track” to “Late Night”'), findsOneWidget);
      }
    });
  }
}
