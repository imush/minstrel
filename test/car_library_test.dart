import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/car/car_library.dart';
import 'package:minstrel/car/car_services.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'library_fixtures.dart';

class FakeSource implements CarSource {
  final Map<String, List<DidlObject>> tree;
  final searches = <String>[];
  List<DidlObject> artistHits = const [];
  List<DidlObject> albumHits = const [];
  List<DidlObject> trackHits = const [];

  final changesController = StreamController<void>.broadcast();
  List<CarServer> list = [carServer()];

  FakeSource(this.tree);

  @override
  Stream<void> get changes => changesController.stream;

  @override
  List<CarServer> get servers => list;

  /// Set to make every browse fail, as patchy coverage does.
  Object? failWith;

  @override
  Future<BrowseResult> browse(String udn, String objectId, {int start = 0, int count = 200}) async {
    if (failWith != null) throw failWith!;
    return browsePage(tree[objectId] ?? const [], start, count);
  }

  @override
  Future<LibrarySearchResult> search(String udn, String query) async {
    searches.add(query);
    return LibrarySearchResult(
      artists: artistHits.whereType<DidlContainer>().toList(),
      albums: albumHits.whereType<DidlContainer>().toList(),
      tracks: trackHits.whereType<DidlItem>().where((i) => i.isAudio).toList(),
    );
  }

  @override
  Future<List<DidlItem>> tracks(String udn, String containerId) async =>
      (tree[containerId] ?? const []).whereType<DidlItem>().where((i) => i.isAudio).toList();
}

void main() {
  late FakeSource source;
  late CarTestPlayer player;
  late MemoryHistory history;
  late CarLibrary car;
  late ValueNotifier<bool> wholeList;

  setUp(() {
    source = FakeSource({
      '0': didl([
        container('albums', 'Albums', cls: 'object.container.storageFolder'),
        container('photos', 'Photos', cls: 'object.container.album.photoAlbum'),
      ]),
      'albums': didl([container('pastorale', 'Symphony No. 6 | "Pastorale"')]),
      'pastorale': didl([
        track('t1', 'Allegro ma non troppo'),
        track('v1', 'Concert film', cls: 'object.item.videoItem.movie'),
        track('t2', 'Andante molto mosso'),
        track('t3', 'Allegro'),
      ]),
    });
    player = CarTestPlayer();
    addTearDown(player.dispose);
    history = MemoryHistory();
    wholeList = ValueNotifier(false);
    addTearDown(wholeList.dispose);
    car = CarLibrary(source, PhonePlayer(player), history)..playFromHereOnTap = wholeList;
  });

  test('top level is the library, plus Recent once something was played', () async {
    expect(car.roots().map((n) => n.id), [CarLibrary.library]);
    final servers = await car.children(CarLibrary.library);
    expect(servers.single.title, 'MinimServer');
    expect(servers.single.subtitle, 'via Home');
    expect(servers.single.browsable, isTrue);
  });

  test('Queue follows the live list and current occurrence even when the network is down', () async {
    final seen = <String>[];
    car.changed.listen(seen.add);
    source.failWith = const SocketException('No network');
    final tracks = source.tree['pastorale']!.whereType<DidlItem>().where((t) => t.isAudio);
    player.loadTracks(tracks);
    player.report(0);
    await pumpEventQueue();
    expect(seen, [CarLibrary.top, CarLibrary.queue]);
    final tab = car.roots().last;
    expect(tab.title, 'Queue');
    expect(tab.browsable, isTrue);
    expect(tab.playable, isFalse);
    final rows = await car.children(tab.id);
    expect(rows.map((n) => n.title), player.played);
    expect(rows.every((n) => n.playable && !n.browsable), isTrue);
    expect(rows.first.subtitle, tracks.first.artistAndAlbum);
    expect(rows.first.art, tracks.first.albumArt);
    expect(rows.map((n) => n.current), [true, false, false]);

    seen.clear();
    player.report(0, playing: false);
    player.queue.add(player.queue.value); // Android Auto reconnected.
    await pumpEventQueue();
    expect(seen, isEmpty);
    player.report(2);
    await pumpEventQueue();
    expect(seen, [CarLibrary.queue]);
    expect((await car.children(tab.id)).map((n) => n.current), [false, false, true]);

    player.loadTracks(tracks.toList().reversed);
    await pumpEventQueue();
    expect(seen, [CarLibrary.queue, CarLibrary.queue], reason: 'replacement at the same position');
    seen.clear();
    player.loadTracks(const []);
    await pumpEventQueue();
    expect(seen, [CarLibrary.top, CarLibrary.queue]);
    expect(car.roots().map((n) => n.id), [CarLibrary.library]);
    expect(await car.children(tab.id), isEmpty);
  });

  test('Queue centers a short CarPlay list but respects absolute Android Auto pages', () async {
    final track = source.tree['pastorale']!.first as DidlItem;
    player.loadTracks(List.filled(CarLibrary.maxItems + 10, track));
    player.report(CarLibrary.maxItems + 4);
    final window = await car.children(CarLibrary.queue, pageSize: 5);
    expect(window.map((n) => n.current), [false, false, true, false, false]);
    expect(window.map((n) => n.id).toSet(), hasLength(5));
    expect(await car.children(CarLibrary.queue), hasLength(CarLibrary.maxItems));
    expect(await car.children(CarLibrary.queue, page: 1, pageSize: CarLibrary.maxItems - 1), hasLength(1));
    expect(await car.children(CarLibrary.queue, page: 1, pageSize: CarLibrary.maxItems), isEmpty);
    player.report(3);
    final page = await car.children(CarLibrary.queue, page: 1, pageSize: 2);
    expect(page.map((n) => n.current), [false, true]);
    player.report(player.entries.length - 1);
    expect((await car.children(CarLibrary.queue, pageSize: 3)).map((n) => n.current), [false, false, true]);
  });

  test('browsing shows audio only', () async {
    final server = (await car.children(CarLibrary.library)).single;
    final top = await car.children(server.id);
    expect(top.map((n) => n.title), ['Albums'], reason: 'photo album left out');
    final albums = await car.children(top.single.id);
    expect(albums.single.title, 'Symphony No. 6 | "Pastorale"');
    final tracks = await car.children(albums.single.id);
    expect(tracks.map((n) => n.title), ['Allegro ma non troppo', 'Andante molto mosso', 'Allegro'],
        reason: 'video left out');
    expect(tracks.every((n) => n.playable && !n.browsable), isTrue);
    expect(tracks.first.art, Uri.parse('http://192.168.1.9:9790/art/t1.jpg'));
  });

  test('a folder that will not load says so, and the row reloads it', () async {
    final server = (await car.children(CarLibrary.library)).single.id;
    final folder = (await car.children(server)).single.id;
    final album = (await car.children(folder)).single.id;
    source.failWith = const SocketException('Connection timed out');
    final trouble = (await car.children(album)).single;
    // Not an empty folder: an empty list reads as a folder with nothing in
    // it, which is what made this fail quietly in the first place.
    expect(trouble.title, 'Try again');
    expect(trouble.subtitle, 'No connection — couldn\'t reach MinimServer');
    expect(trouble.browsable, isTrue);
    expect(trouble.playable, isFalse);

    // Pressing it while still out of signal says the same thing again.
    expect((await car.children(trouble.id)).single.title, 'Try again');

    // Back in signal, the same row brings up the folder it stood for.
    source.failWith = null;
    final back = await car.children(trouble.id);
    expect(back.map((n) => n.title),
        ['Allegro ma non troppo', 'Andante molto mosso', 'Allegro']);
  });

  test('each Try again is a new row, so the car asks afresh when it is pressed', () async {
    final server = (await car.children(CarLibrary.library)).single.id;
    source.failWith = const SocketException('Connection timed out');
    final first = (await car.children(server)).single;
    final again = (await car.children(first.id)).single;
    expect(again.title, 'Try again');
    expect(again.id, isNot(first.id));
  });

  test('back in signal, a folder that would not load reloads by itself', () async {
    final server = (await car.children(CarLibrary.library)).single.id;
    source.failWith = const SocketException('Connection timed out');
    final trouble = (await car.children(server)).single;
    await car.children(trouble.id); // pressed, still out of signal
    final asked = <String>[];
    car.changed.listen(asked.add);

    await car.retryFailed();
    await Future<void>.delayed(Duration.zero);
    expect(asked, isEmpty, reason: 'still out of signal');

    source.failWith = null;
    await car.retryFailed();
    await Future<void>.delayed(Duration.zero);
    // Both the folder and the page opened from its row are asked for again.
    expect(asked, unorderedEquals([server, trouble.id]));
    expect((await car.children(server)).single.title, isNot('Try again'));
  });

  test('a car tap respects the live setting and remembers the album', () async {
    final album = (await car.children(
            (await car.children((await car.children((await car.children(CarLibrary.library)).single.id)).single.id))
                .single
                .id));
    await car.play(album[1].id);
    expect(player.played, ['Andante molto mosso'], reason: 'with the option off, a tap plays one track');
    expect(player.start, 0);
    wholeList.value = true;
    await car.play(album[1].id);
    expect(player.played, album.map((t) => t.title));
    expect(player.start, 1);
    car.playFromHereWraps = ValueNotifier(true);
    await car.play(album[1].id);
    expect(player.played, ['Andante molto mosso', 'Allegro', album.first.title]);
    expect(player.start, 0);
    car.playFromHereWraps = null;

    expect(car.roots().map((n) => n.id), [CarLibrary.history, CarLibrary.library, CarLibrary.queue]);
    final recent = await car.children(CarLibrary.history);
    expect(recent.single.title, 'Album');
    expect(recent.single.browsable, isTrue);
    // A remembered folder opens again, ids and all.
    expect((await car.children(recent.single.id)).length, 3);
  });

  test('history keeps the latest first, without repeats', () async {
    await car.remember('u', 'a', 'A', null);
    await car.remember('u', 'b', 'B', null);
    await car.remember('u', 'a', 'A again', null);
    expect((await car.children(CarLibrary.history)).map((n) => n.title), ['A again', 'B']);
  });

  test('a later page keeps the whole playlist and the tapped occurrence', () async {
    wholeList.value = true;
    source.tree['big'] = didl([for (var i = 0; i < 30; i++) track('x$i', 'Track $i')]);
    final page2 = await car.children('c|uuid%3Aminim|big', page: 1, pageSize: 10);
    expect(page2.first.title, 'Track 10');
    expect(page2.length, 10);
    await car.play(page2.first.id);
    expect(player.start, 10);
    expect(player.played, hasLength(30));
    source.tree['big']![12] = didl([track('x10', 'Track 10')]).single;
    final repeated = await car.children('c|uuid%3Aminim|big', page: 1, pageSize: 10);
    await car.play(repeated[2].id);
    expect(player.start, 12);
    await car.play('t|uuid%3Aminim|big|x11');
    expect(player.start, 11, reason: 'older menus only saved the item ID');
  });

  test('search lists artists, albums, then tracks', () async {
    source.artistHits = didl([container('walter', 'Bruno Walter', cls: 'object.container.person.musicArtist')]);
    source.albumHits = didl([container('pastorale', 'Pastorale')]);
    source.trackHits = didl([track('t2', 'Andante molto mosso'), track('v1', 'Film', cls: 'object.item.videoItem')]);
    final hits = await car.search('walter pastorale');
    expect(hits.map((n) => n.title), ['Bruno Walter', 'Pastorale', 'Andante molto mosso']);
    expect(source.searches, ['walter pastorale']);
    expect(hits.first.browsable, isTrue, reason: 'an artist opens like a folder');
    await car.play(hits[1].id);
    expect(player.played.length, 3, reason: 'album plays whole');
    await car.play(hits.last.id);
    expect(player.played, ['Andante molto mosso'], reason: 'a found track plays alone');
    wholeList.value = true;
    source.trackHits = didl([track('t1', 'First'), track('t3', 'Last')]);
    final next = await car.search('more');
    await car.play(next.last.id);
    expect(player.played, ['Last'], reason: 'even with Play from here on tap');
    expect(player.start, 0);
  });

  test('spoken requests lose the words around what to find', () async {
    expect(spokenQuery('find Haydn symphony 104'), 'Haydn symphony 104');
    expect(spokenQuery('Search for Dvorak cello concerto please'), 'Dvorak cello concerto');
    expect(spokenQuery('can you play symphony 104 by Haydn on Minstrel'), 'symphony 104 Haydn');
    expect(spokenQuery('Show Boat'), 'Show Boat');
    expect(spokenQuery('Abbey Road'), 'Abbey Road');
    await car.search('find walter pastorale');
    expect(source.searches.last, 'walter pastorale');
  });

  test('voice: an album if one matches, else tracks, else resume', () async {
    source.albumHits = didl([container('pastorale', 'Pastorale')]);
    await car.playFromSearch('pastorale');
    expect(player.played.length, 3);

    source.albumHits = const [];
    source.trackHits = didl([track('t3', 'Allegro')]);
    await car.playFromSearch('allegro');
    expect(player.played, ['Allegro']);

    await car.playFromSearch('');
    expect(player.resumed, isTrue);
  });

  test('a new server icon updates the library without changing the folder id', () async {
    final before = (await car.children(CarLibrary.library)).single;
    final seen = <String>[];
    car.changed.listen(seen.add);
    final icon = Uri.parse('http://server/logo.png');
    source.list = [carServer(icon: icon)];
    source.changesController.add(null);
    await pumpEventQueue();
    source.list = [carServer(icon: icon)];
    source.changesController.add(null);
    await pumpEventQueue();
    expect(seen, [CarLibrary.library]);
    final after = (await car.children(CarLibrary.library)).single;
    expect(after.id, before.id);
    expect(after.art, icon);
  });

  test('tells the car when servers come and go, and when Recent appears', () async {
    final seen = <String>[];
    car.changed.listen(seen.add);
    source.changesController.add(null); // a renderer, say: no change
    source.list = [...source.list, carServer(udn: 'uuid:b', name: 'B', via: null)];
    source.changesController.add(null);
    await car.remember('u', 'a', 'A', null);
    await car.remember('u', 'b', 'B', null);
    await pumpEventQueue();
    expect(seen, [CarLibrary.library, CarLibrary.top, CarLibrary.history, CarLibrary.history]);
  });

  test('unknown ids are harmless', () async {
    expect(await car.children('nonsense'), isEmpty);
    await car.play('nonsense');
    expect(player.played, isEmpty);
  });
}
