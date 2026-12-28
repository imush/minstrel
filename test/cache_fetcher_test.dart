// What fills the cache: tracks that were actually played, fetched on the
// home network and remembered until the next visit if we are away.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/cache/device_storage.dart';
import 'package:minstrel/cache/audio_check.dart';
import 'package:minstrel/cache/progressive_download.dart';
import 'package:minstrel/playback/queued_audio_source.dart';
import 'package:minstrel_core/minstrel_core.dart';

const mb = 1024 * 1024;

Uri homeUrl(String path) => Uri.parse('http://127.0.0.1:47380/h/home1/u/192.168.1.9:9790/$path');

DidlResource res(String path, {String mime = 'audio/flac', int? bitsPerSample}) =>
    DidlResource(
      uri: homeUrl(path),
      protocolInfo: ProtocolInfo.parse('http-get:*:$mime:*'),
      bitsPerSample: bitsPerSample,
      sampleFrequency: 44100,
    );

DidlItem item(DidlResource r, {String? udn, String? ref}) => parseDidlLite('<DIDL-Lite '
        'xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        '<item id="1" parentID="0" restricted="1"${ref == null ? '' : ' refID="$ref"'}><dc:title>A Track</dc:title>'
        '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
        '<res protocolInfo="http-get:*:${r.mimeType}:*"'
        '${r.size == null ? '' : ' size="${r.size}"'}>${r.uri}</res>'
        '</item></DIDL-Lite>', serverUdn: udn)
    .whereType<DidlItem>()
    .single;

// Serve a home URL on the test audio socket without pairing a second server.
class _TestRoute extends HomeProxy {
  @override
  final int port;
  HomeStatus route = const HomeStatus(HomeState.connected, viaSatellite: true);

  _TestRoute(this.port);

  @override
  HomeStatus status(String id) => route;
}

void main() {
  late Directory root;
  late CacheStore store;
  late HomeProxy proxy;
  late CacheFetcher fetcher;
  var home = true;
  var fetched = <Uri>[];
  late bool Function(Uri) downloadWorks;
  var downloadSize = 2 * mb;

  CacheFetcher build() => CacheFetcher(
        store,
        proxy,
        onFreeConnection: (_) => home,
        download: (from, into) async {
          fetched.add(from);
          if (!downloadWorks(from)) return false;
          await into.writeAsBytes(List.filled(downloadSize, 0));
          return true;
        },
      );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('minstrel-fetch-test');
    proxy = HomeProxy();
    await proxy.start(port: 0);
    home = true;
    fetched = [];
    downloadWorks = (_) => true;
    downloadSize = 2 * mb;
    store = CacheStore(Directory('${root.path}/cache'),
        space: () async => const StorageSpace(free: 100 * gigabyte, total: 128 * gigabyte))
      ..budget = 10 * mb;
    await store.load();
    fetcher = build();
    await fetcher.load();
  });

  tearDown(() async {
    fetcher.close();
    // Let an in-flight transfer and its queued writes finish before
    // removing the directory. A closed fetcher starts no new work.
    await fetcher.pump();
    await fetcher.saved;
    await store.flushArtwork(); // Also waits for queued last-played writes.
    await proxy.close();
    await root.delete(recursive: true);
  });

  void failNextAdoption() {
    store.playingKey = () {
      store.playingKey = null;
      throw StateError('Storage lookup interrupted during adoption');
    };
  }

  /// Plays a track, and lets the fetcher finish whatever it started.
  Future<void> play(String path, {String mime = 'audio/flac', int? bits}) async {
    final r = res(path, mime: mime, bitsPerSample: bits);
    fetcher.notePlayed(item(r), r);
    await fetcher.pump();
    await fetcher.saved;
  }

  test('a track that was played is fetched at home', () async {
    await play('a.flac');
    expect(store.entry('192.168.1.9:9790/a.flac'), isNotNull);
    expect(store.bytes, 2 * mb);
    expect(fetcher.wanted, isEmpty);
  });

  test('the fetch goes through this proxy, whatever port the URL remembers', () async {
    await play('a.flac');
    expect(fetched.single.port, proxy.port,
        reason: 'a URL saved in an earlier run names a port that is gone');
  });

  test('away from home it is remembered rather than fetched', () async {
    home = false;
    await play('a.flac');
    expect(fetched, isEmpty, reason: 'an album is not worth somebody\'s mobile data');
    expect(fetcher.wanted.single.key, '192.168.1.9:9790/a.flac');
    expect(store.bytes, 0);
  });

  test('the next visit home collects what was wanted', () async {
    home = false;
    await play('a.flac');
    await play('b.flac');
    expect(store.bytes, 0);

    home = true;
    await fetcher.pump();
    expect(store.entry('192.168.1.9:9790/a.flac'), isNotNull);
    expect(store.entry('192.168.1.9:9790/b.flac'), isNotNull);
    expect(fetcher.wanted, isEmpty);
  });

  test('the newest wish is collected first', () async {
    home = false;
    await play('old.flac');
    await play('new.flac');
    expect(fetcher.wanted.first.key, '192.168.1.9:9790/new.flac');
  });

  test('playing a track again does not queue it twice', () async {
    home = false;
    await play('a.flac');
    await play('a.flac');
    expect(fetcher.wanted, hasLength(1));
  });

  test('what is already held at that quality is not fetched again', () async {
    await play('a.flac', bits: 16);
    fetched.clear();
    await play('a.flac', bits: 16);
    expect(fetched, isEmpty);
  });

  test('a better copy is worth fetching over one already held', () async {
    await play('a.flac', mime: 'audio/mpeg');
    fetched.clear();
    await play('a.flac', bits: 24);
    expect(fetched, hasLength(1));
    expect(store.entry('192.168.1.9:9790/a.flac')!.resource.mimeType, 'audio/flac');
  });

  test('a server on this network is cached too, launchpad or no', () async {
    // Reached directly rather than through a home: somebody's NAS on the
    // LAN. At home this is also how a paired home's own server is browsed.
    final r = DidlResource(
      uri: Uri.parse('http://192.168.1.9:9790/track.flac'),
      protocolInfo: ProtocolInfo.parse('http-get:*:audio/flac:*'),
    );
    fetcher.notePlayed(item(r), r);
    await fetcher.pump();
    expect(store.entry('192.168.1.9:9790/track.flac'), isNotNull);
  });

  test('a relayed URL is not cached: that is somebody else fetching', () async {
    final r = DidlResource(
      uri: Uri.parse('http://192.168.1.5:47380/r/tok/h/home1/u/192.168.1.9:9790/a.flac'),
      protocolInfo: ProtocolInfo.parse('http-get:*:audio/flac:*'),
    );
    fetcher.notePlayed(item(r), r);
    await fetcher.pump();
    expect(fetcher.wanted, isEmpty);
    expect(fetched, isEmpty);
  });

  test('nothing is fetched while the cache is off', () async {
    store.enabled = false;
    await play('a.flac');
    expect(fetched, isEmpty);
  });

  test('nothing is fetched once the device is nearly full', () async {
    store = CacheStore(store.dir,
        space: () async => const StorageSpace(free: gigabyte, total: 128 * gigabyte))
      ..budget = 10 * mb;
    await store.load();
    fetcher = build();
    home = false; // queue it first, so the brake is what stops the fetch
    await play('a.flac');
    home = true;
    await fetcher.pump();
    expect(fetched, isEmpty);
    expect(fetcher.wanted, hasLength(1), reason: 'still wanted once there is room');
  });

  test('failed downloads remain pending without spinning', () async {
    home = false;
    await play('bad.flac');
    await play('good.flac');
    downloadWorks = (_) => false;
    home = true;
    await fetcher.pump();
    await fetcher.saved;
    expect(store.bytes, 0);
    expect(fetcher.wanted, hasLength(2));
    expect(fetched, hasLength(2));
    downloadWorks = (_) => true;
    final again = build();
    addTearDown(again.close);
    await again.load();
    await again.pump();
    expect(again.wanted, isEmpty);
    expect(store.entries, hasLength(2));
  });

  test('a half-written file is not left where it could look like a hit', () async {
    home = false;
    await play('a.flac');
    downloadWorks = (_) => false;
    home = true;
    await fetcher.pump();
    final left = await store.dir
        .list()
        .where((f) => f.uri.pathSegments.last.startsWith('fetching-'))
        .toList();
    expect(left, isEmpty);
  });

  test('what is wanted survives a restart', () async {
    home = false;
    await play('a.flac');

    final again = build();
    await again.load();
    expect(again.wanted.single.key, '192.168.1.9:9790/a.flac');
    expect(again.wanted.single.resource.mimeType, 'audio/flac');
  });

  test('only unidentified temporary files from legacy downloads are swept', () async {
    await store.dir.create(recursive: true);
    final partial = File('${store.dir.path}/fetching-123');
    await partial.writeAsBytes(List.filled(mb, 0));

    await build().load();
    expect(partial.existsSync(), isFalse);
  });

  test('the queue file is not mistaken for a stray and swept', () async {
    home = false;
    await play('a.flac');
    await store.load(); // no index yet, so the stray sweep runs

    final again = build();
    await again.load();
    expect(again.wanted, hasLength(1));
  });

  group('asked for outright', () {
    /// Downloading, as the browse page would: whatever the network.
    Future<({int queued, int waiting, int held, int unplayable})> download(
      List<String> paths, {
      bool pin = false,
      String mime = 'audio/flac',
    }) async {
      final done = fetcher.request(
          [for (final p in paths) item(res(p, mime: mime))], pin: pin);
      await fetcher.pump();
      await fetcher.saved;
      return done;
    }

    test('a download happens away from home too: that is the point', () async {
      home = false; // the hotel the night before the flight
      expect((await download(['a.flac'])).queued, 1);
      expect(store.entry('192.168.1.9:9790/a.flac'), isNotNull);
      expect(fetcher.wanted, isEmpty);
    });

    test('it goes before tracks merely played', () async {
      home = false;
      await play('played.flac');
      await download(['asked.flac']);
      expect(fetched.single.path, endsWith('asked.flac'),
          reason: 'the played one still waits for a network nobody pays for');
      expect(fetcher.wanted.single.key, '192.168.1.9:9790/played.flac');
    });

    test('pinning is asked for at the same time, or not', () async {
      home = false;
      await download(['loose.flac']);
      await download(['kept.flac'], pin: true);
      expect(store.entry('192.168.1.9:9790/loose.flac')!.pinned, isFalse);
      expect(store.entry('192.168.1.9:9790/kept.flac')!.pinned, isTrue);
    });

    test('a track already held can still be pinned', () async {
      await play('a.flac');
      // fetcher.saved covers the queue file. The store notifies after writing the pin to its index.
      final pinned = Completer<void>();
      store.addListener(pinned.complete);
      addTearDown(() => store.removeListener(pinned.complete));
      final again = await download(['a.flac'], pin: true);
      expect(again.queued, 0, reason: 'nothing to fetch');
      expect(again.held, 1, reason: 'it is here, which is not the same as nothing');
      await pinned.future;
      expect(store.entry('192.168.1.9:9790/a.flac')!.pinned, isTrue);
    });

    test('asking again for what is still waiting does not count twice', () async {
      // Asked twice before the fetch has had a chance to run. A request
      // ignores the network gate, so pumping between the two would have
      // fetched it and the second would rightly say it is here.
      final first = fetcher.request([item(res('a.flac'))]);
      final second = fetcher.request([item(res('a.flac'))]);
      expect(first.queued, 1);
      expect(second.queued, 0);
      expect(second.waiting, 1, reason: 'it was already asked for');
      expect(fetcher.wanted, hasLength(1), reason: 'and only wanted once');

      await fetcher.pump();
      await fetcher.saved;
      expect(store.entry('192.168.1.9:9790/a.flac'), isNotNull);
      expect(fetched, hasLength(1), reason: 'fetched once, not twice');
    });

    test('a format this device cannot play is said so, not called held', () async {
      // Reported as "already here" once, which was plainly untrue.
      final done = await download(['odd.ra'], mime: 'audio/vnd.rn-realaudio');
      expect(done.unplayable, 1);
      expect(done.held, 0);
      expect(done.queued, 0);
      expect(fetcher.wanted, isEmpty);
    });

    test('a mixed album reports each part of what happened', () async {
      await play('here.flac');
      home = false;
      final done = fetcher.request([
        item(res('here.flac')),
        item(res('new.flac')),
        item(res('odd.ra', mime: 'audio/vnd.rn-realaudio')),
      ]);
      expect(done.held, 1);
      expect(done.queued, 1);
      expect(done.unplayable, 1);
    });

    test('what a download needs is known before it starts', () async {
      final items = [
        for (final p in ['a.flac', 'b.flac'])
          item(DidlResource(
            uri: homeUrl(p),
            protocolInfo: ProtocolInfo.parse('http-get:*:audio/flac:*'),
            size: 3 * mb,
          )),
      ];
      final e = fetcher.estimate(items);
      expect(e.bytes, 6 * mb);
      expect(e.unknown, 0);
      expect(e.room, 10 * mb, reason: 'the whole budget, with nothing pinned');
      expect(e.bytes, lessThan(e.room));
    });

    test('a pin eats into what a download can use', () async {
      await play('pinned.flac');
      await store.setPinned('192.168.1.9:9790/pinned.flac', true);
      expect(fetcher.estimate(const []).room, 8 * mb);
    });

    test('tracks of unknown size are counted apart, not guessed at', () {
      final e = fetcher.estimate([item(res('a.flac'))]);
      expect(e.bytes, 0);
      expect(e.unknown, 1);
    });
  });

  group('preloading', () {
    QueueEntry queued(String path) {
      final r = res(path);
      return QueueEntry(item(r), r);
    }

    test('nearest first, transient, at most three, without duplicating held music', () async {
      home = false;
      final tracks = ['a', 'b', 'c', 'd'].map(queued).toList();
      fetcher.preload(tracks);
      expect(fetcher.pendingRequests, 0);
      expect(fetcher.wanted, isEmpty);
      await fetcher.pump();
      expect(fetched.map((u) => u.pathSegments.last), ['a', 'b', 'c']);
      expect(await File('${store.dir.path}/wanted.json').exists(), isFalse);
      fetcher.preload([tracks[1], tracks[3], tracks[3]]);
      await fetcher.pump();
      expect(fetched.map((u) => u.pathSegments.last), ['a', 'b', 'c', 'd']);
    });

    test('shares the worker with explicit requests and played tracks', () async {
      final played = queued('played');
      fetcher.notePlayed(played.item, played.resource);
      fetcher.preload([queued('next'), queued('requested')]);
      fetcher.request([queued('requested').item], pin: true);
      await fetcher.pump();
      expect(fetched.map((u) => u.pathSegments.last), ['requested', 'next', 'played']);
      expect(store.entry('192.168.1.9:9790/requested')!.pinned, isTrue);
    });

    test('keeps the active file available for seeks until playback moves on', () async {
      store.budget = 2 * mb;
      await play('playing');
      final key = CacheStore.keyFor(homeUrl('playing'))!;
      final file = store.fileOf(store.entry(key)!);
      store.playingKey = () => key;
      fetcher.preload([queued('next')]);
      await fetcher.pump();
      expect(file.existsSync(), isTrue);
      store.playingKey = null;
      fetcher.preload([queued('next')]);
      await fetcher.pump();
      expect(file.existsSync(), isFalse);
      expect(store.entry(CacheStore.keyFor(homeUrl('next'))!), isNotNull);
    });

    test('a distant preload cannot evict the next track or a pin', () async {
      store.budget = 4 * mb;
      fetcher.request([queued('pinned').item], pin: true);
      fetcher.preload([queued('next'), queued('distant')]);
      await fetcher.pump();
      expect(store.entry('192.168.1.9:9790/next'), isNotNull);
      expect(store.entry('192.168.1.9:9790/pinned')!.pinned, isTrue);
      expect(store.entry('192.168.1.9:9790/distant'), isNull);
    });

    test('a converted response is stored as AAC even for a FLAC URL', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.headers.set('x-minstrel-transcoded', 'aac-192');
        request.response.add([1, 2, 3]);
        await request.response.close();
      });
      final uri = Uri.http('127.0.0.1:${server.port}', '/track.flac');
      final track = res('track.flac').withUri(uri);
      fetcher = CacheFetcher(store, proxy);
      fetcher.preload([QueueEntry(item(track), track)]);
      await fetcher.pump();
      final hit = store.entry(CacheStore.keyFor(uri)!)!;
      expect(hit.resource.mimeType, 'audio/aac');
      expect(hit.resource.bitrate, 24000);
      expect(hit.file, endsWith('.aac'));
      expect(hit.resource.atLeast(track), isFalse);
      fetcher.request([item(track)], pin: true);
      await fetcher.pump();
      expect(store.entry(hit.key)!.pinned, isTrue);
    });

    test('a skip cancels the old window and discards a late result', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      fetcher = CacheFetcher(store, proxy, download: (from, into) async {
        fetched.add(from);
        if (from.path.endsWith('/old')) {
          started.complete();
          await release.future;
        }
        await into.writeAsBytes([1, 2, 3]);
        return true;
      });
      fetcher.preload([queued('old'), queued('stale')]);
      await started.future;
      fetcher.preload([queued('new')]);
      release.complete();
      await fetcher.pump();
      expect(fetched.map((u) => u.pathSegments.last), ['old', 'new']);
      expect(store.entry('192.168.1.9:9790/old'), isNull);
      expect(store.entry('192.168.1.9:9790/new'), isNotNull);
    });

    test('disabled cache, zero budget and cancelled window start no transfer', () async {
      store.enabled = false;
      fetcher.preload([queued('a')]);
      await fetcher.pump();
      store.enabled = true;
      store.budget = 0;
      fetcher.preload([queued('b')]);
      await fetcher.pump();
      store.budget = 10 * mb;
      fetcher.preload([queued('c')]);
      fetcher.preload(const []);
      await fetcher.pump();
      expect(fetched, isEmpty);
    });
  });

  group('progressive playback', () {
    late HttpServer server;
    late QueueEntry track;
    final client = MockClient((_) => throw StateError('Unexpected independent audio stream'));

    QueueEntry local(String name) {
      final r = res(name).withUri(Uri.http('127.0.0.1:${server.port}', '/$name'));
      return QueueEntry(item(r), r);
    }

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      track = local('playing.flac');
      fetcher = CacheFetcher(store, proxy)..allowPreload = true;
    });

    tearDown(() => server.close(force: true));

    Future<void> prefix(HttpResponse response, {int length = 6}) async {
      response.bufferOutput = false;
      response.contentLength = length;
      response.add([1, 2, 3]);
      await response.flush();
    }

    Future<Socket> prefixSocket(HttpResponse response) async {
      response.contentLength = 6;
      final socket = await response.detachSocket();
      socket.add([1, 2, 3]);
      await socket.flush();
      return socket;
    }

    Future<void> tail(HttpResponse response) async {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('content-range', 'bytes 3-5/6');
      response.add([4, 5, 6]);
      await response.close();
    }

    // Wait for the writer, not merely the server's socket flush.
    Future<File> savedPrefix(QueueEntry entry) async {
      final key = CacheStore.keyFor(entry.resource.uri)!;
      while (store.partial(key)?.bytes != 3) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      return store.partial(key)!.file;
    }

    Future<List<int>> readRange(QueuedAudioSource source, int start, int end) async {
      final result = await source.request(start, end);
      return result.stream.expand((chunk) => chunk).toList().timeout(const Duration(seconds: 4));
    }

    for (final reason in ['404', 'invalid audio', 'bad digest', 'empty stream']) {
      test('three $reason responses hold only that track until an explicit retry', () async {
        var attempts = 0;
        server.listen((request) async {
          final response = request.response;
          if (request.uri.path != '/playing.flac' || ++attempts > 3) {
            response.add([1, 2, 3]);
          } else if (reason == '404') {
            response.statusCode = 404;
          } else if (reason == 'invalid audio') {
            response.headers.contentType = ContentType.html;
            response.write('Sign in');
          } else if (reason == 'bad digest') {
            response.headers.set('repr-digest', 'sha-256=:${base64.encode(sha256.convert([0]).bytes)}:');
            response.add([4, 5, 6]);
          } else {
            response.headers.chunkedTransferEncoding = true;
          }
          await response.close();
        });
        final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
        for (var i = 0; i < 3; i++) {
          try {
            await (await source.request()).stream.drain<void>();
          } on HttpException {
            // The writer can detect a bad body after the reader attaches.
          }
          await fetcher.saved;
        }
        expect(source.blocked, isTrue);
        expect(source.missing, isFalse);
        await expectLater(source.request(), throwsA(isA<HttpException>()));
        final next = local('next.flac');
        fetcher.preload([track, next]);
        await fetcher.pump();
        expect(attempts, 3);
        expect(store.entry(CacheStore.keyFor(next.resource.uri)!), isNotNull);
        source.retry();
        expect(await readRange(source, 0, 3), [1, 2, 3]);
        expect(attempts, 4);
      }, timeout: const Timeout(Duration(seconds: 12)));
    }

    test('a failed adoption clears the indicator, keeps the transfer and lets the next preload run', () async {
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.uri.path);
        request.response.add([1, 2, 3]);
        await request.response.close();
      });
      failNextAdoption();
      final next = local('next.flac');
      fetcher.preload([track, next]);
      await fetcher.pump();
      final key = CacheStore.keyFor(track.resource.uri)!;
      expect(fetcher.fetching, isNull);
      expect(store.partial(key)?.bytes, 3);
      expect(store.entry(CacheStore.keyFor(next.resource.uri)!), isNotNull);
      fetcher.current(track);
      final transfer = (await fetcher.open(track))!;
      expect(await transfer.kept, isTrue);
      expect(store.entry(key)?.bytes, 3);
      expect(requests, ['/playing.flac', '/next.flac']);
    });

    for (final restart in [false, true]) {
      test('a seek plays the tail first, then fills only the missing range (restart: $restart)', () async {
        final requests = <String?>[];
        final gap = Completer<void>();
        final finish = Completer<void>();
        server.listen((request) async {
          final range = request.headers.value('range');
          requests.add(range);
          final response = request.response;
          response.headers.set('etag', '"same"');
          if (range == null) {
            await prefix(response, length: 12);
            await finish.future;
            return;
          }
          expect(request.headers.value('if-range'), '"same"');
          response.statusCode = HttpStatus.partialContent;
          if (range == 'bytes=8-') {
            response.headers.set('content-range', 'bytes 8-11/12');
            response.add([9, 10, 11, 12]);
          } else {
            expect(range, 'bytes=3-7');
            if (!gap.isCompleted) {
              gap.complete();
              await finish.future;
              if (restart) return;
            }
            response.headers.set('content-range', 'bytes 3-7/12');
            response.add([4, 5, 6, 7, 8]);
          }
          await response.close();
        });
        fetcher.current(track);
        final key = CacheStore.keyFor(track.resource.uri)!;
        QueuedAudioSource source() => QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
        var audio = source();
        expect(await readRange(audio, 0, 3), [1, 2, 3]);
        expect(await readRange(audio, 8, 12), [9, 10, 11, 12]);
        await gap.future.timeout(const Duration(seconds: 4));
        expect(store.partial(key)?.bytes, 7);
        expect(store.entry(key), isNull);
        expect(await readRange(audio, 9, 11), [10, 11]);
        if (restart) {
          fetcher.close();
          await fetcher.saved;
          await store.load();
          expect(store.partial(key)?.bytes, 7);
          fetcher = CacheFetcher(store, proxy)..allowPreload = true;
          fetcher.current(track);
          audio = source();
          expect(await readRange(audio, 8, 12), [9, 10, 11, 12]);
        }
        finish.complete();
        await fetcher.saved;
        final file = store.fileOf(store.entry(key)!);
        expect(await file.readAsBytes(), List.generate(12, (i) => i + 1));
        expect(requests, [null, 'bytes=8-', 'bytes=3-7', if (restart) 'bytes=3-7']);
      });
    }

    test('a seek can use a server that ignores Range without exposing a hole', () async {
      final requests = <String?>[];
      final finish = Completer<void>();
      server.listen((request) async {
        requests.add(request.headers.value('range'));
        final response = request.response;
        response.headers.set('etag', '"same"');
        if (requests.length == 1) {
          await prefix(response);
          await finish.future;
          return;
        }
        response.add([1, 2, 3, 4, 5, 6]);
        await response.close();
      });
      final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
      expect(await readRange(source, 0, 3), [1, 2, 3]);
      expect(await readRange(source, 5, 6), [6]);
      finish.complete();
      await fetcher.saved;
      expect(requests, [null, 'bytes=5-']);
      expect(await store.fileOf(store.entries.single).readAsBytes(), [1, 2, 3, 4, 5, 6]);
    });

    test('a server restart without a network event keeps the preload past five failures', () async {
      final requests = <String?>[];
      server.listen((request) async {
        requests.add(request.headers.value('range'));
        final response = request.response;
        response.headers.set('etag', '"same"');
        if (requests.length == 1) {
          (await prefixSocket(response)).destroy();
        } else if (requests.length <= 5) {
          response.statusCode = requests.length.isEven ? 503 : 504;
          await response.close();
        } else {
          await tail(response);
        }
      });
      fetcher.preload([track]);
      await fetcher.pump();
      expect(requests, [null, ...List.filled(5, 'bytes=3-')]);
      expect(await store.fileOf(store.entries.single).readAsBytes(), [1, 2, 3, 4, 5, 6]);
    }, timeout: const Timeout(Duration(seconds: 45)));

    test('a resumed download refuses bytes from a file with a new date', () async {
      final requests = <String?>[];
      server.listen((request) async {
        requests.add(request.headers.value('range'));
        final response = request.response;
        response.headers.set('etag', '"same"');
        if (requests.length == 1) {
          response.headers.set('last-modified', 'Mon, 14 Dec 2026 10:00:00 GMT');
          (await prefixSocket(response)).destroy();
          return;
        }
        response.headers.set('last-modified', 'Mon, 21 Dec 2026 04:17:03 GMT');
        if (requests.length == 2) return tail(response);
        response.add([7, 8, 9, 10, 11, 12]);
        await response.close();
      });
      fetcher.preload([track]);
      await fetcher.pump();
      expect(requests.take(2), [null, 'bytes=3-']);
      final key = CacheStore.keyFor(track.resource.uri)!;
      expect(store.entry(key), isNull);
      fetcher.current(track);
      final transfer = (await fetcher.open(track))!;
      expect(await transfer.kept, isTrue);
      expect(await store.fileOf(store.entry(key)!).readAsBytes(), [7, 8, 9, 10, 11, 12]);
    });

    test('a download that fails its format check is logged and not kept', () async {
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.add([1, 2, 3]);
        await request.response.close();
      });
      final checked = <String>[];
      fetcher = CacheFetcher(store, proxy, checkFile: (path) async {
        checked.add(path);
        return checked.length == 1 ? const AudioProblem(2, Duration(seconds: 3), 'Frame fails its checksum') : null;
      })..allowPreload = true;
      final key = CacheStore.keyFor(track.resource.uri)!;
      final logged = <String?>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message);
      try {
        fetcher.preload([track]);
        await fetcher.pump();
      } finally {
        debugPrint = print;
      }
      expect(store.entry(key), isNull);
      expect(store.partial(key), isNull);
      expect(File(checked.single).existsSync(), isFalse);
      expect(logged.single, contains('Frame fails its checksum at byte 2 (0:03)'));
      fetcher.current(track);
      final transfer = (await fetcher.open(track))!;
      expect(await transfer.kept, isTrue);
      expect(requests, 2);
      expect(await store.fileOf(store.entry(key)!).readAsBytes(), [1, 2, 3]);
    });

    test('a track that keeps arriving damaged streams uncached and stays playable', () async {
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.add([1, 2, 3]);
        await request.response.close();
      });
      fetcher = CacheFetcher(store, proxy,
          checkFile: (_) async => const AudioProblem(0, null, 'Frame fails its checksum'))..allowPreload = true;
      fetcher.current(track);
      final key = CacheStore.keyFor(track.resource.uri)!;
      for (var i = 0; i < CacheFetcher.damagedLimit; i++) {
        final transfer = (await fetcher.open(track))!;
        expect(await transfer.kept, isFalse);
      }
      expect(await fetcher.open(track), isNull);
      expect(fetcher.blocked(track), isFalse);
      fetcher.preload([track]);
      await fetcher.pump();
      expect(requests, CacheFetcher.damagedLimit);
      expect(store.entry(key), isNull);
      fetcher.retry(track);
      expect(await fetcher.open(track), isNotNull);
    });

    test('a refused range falls back to one checked full transfer through the cache', () async {
      final requests = <String?>[];
      server.listen((request) async {
        requests.add(request.headers.value('range'));
        final response = request.response;
        response.headers.set('etag', '"same"');
        if (requests.length == 1) return prefix(response);
        if (requests.length == 2) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        } else {
          response.add([1, 2, 3, 4, 5, 6]);
        }
        await response.close();
      });
      final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
      expect(await readRange(source, 0, 3), [1, 2, 3]);
      expect(await readRange(source, 5, 6), [6]);
      await fetcher.saved;
      expect(requests, [null, 'bytes=5-', null]);
      expect(source.playingFromCache, isTrue);
      expect(await store.fileOf(store.entries.single).readAsBytes(), [1, 2, 3, 4, 5, 6]);
    });

    test('a local storage failure allows direct playback and reports the source', () async {
      final blocked = File('${root.path}/blocked');
      await blocked.create();
      final broken = CacheStore(Directory('${blocked.path}/cache'), space: store.space)..budget = store.budget;
      final writer = CacheFetcher(broken, proxy)..allowPreload = true;
      addTearDown(writer.close);
      final direct = MockClient((req) async {
        expect(req.url, track.resource.uri);
        return http.Response.bytes([1, 2, 3], 200);
      });
      final source = QueuedAudioSource(track, (e) => e.resource, direct, cache: writer);
      expect(await readRange(source, 0, 3), [1, 2, 3]);
      expect(source.playingFromCache, isFalse);
      expect(source.cachedOrigin, isNull);
      await writer.saved;
    });

    test('a failed cached seek never forwards a stale offset to the original encoding', () async {
      final direct = MockClient((req) async {
        expect(req.headers['range'], isNull);
        return http.Response.bytes([1, 2, 3], 200);
      });
      final source = QueuedAudioSource(track,
          (e) => e.resource.withUri(File('${root.path}/unavailable.aac').uri), direct);
      await expectLater(source.request(20, 40), throwsA(isA<FileSystemException>()));
      await expectLater(source.request(20, 40), throwsA(isA<HttpException>()));
      final response = await source.request();
      expect(await response.stream.expand((b) => b).toList(), [1, 2, 3]);
      expect(source.playingFromCache, isFalse);
    });

    for (final outcome in ['missing', 'timeout', 'different fault', 'route changed', 'no satellite', 'empty']) {
      test('only the original server via satellite can invalidate a saved prefix ($outcome)', () async {
        final route = _TestRoute(server.port);
        if (outcome == 'no satellite') route.route = const HomeStatus(HomeState.connected, atHome: true);
        final control = route.rehome(homeUrl('control'));
        final queries = <String>[];
        final soap = SoapClient(MockClient((request) async {
          expect(request.url, control);
          queries.add(request.body);
          if (outcome == 'timeout') throw TimeoutException('No answer');
          if (outcome == 'route changed') route.route = const HomeStatus(HomeState.unreachable);
          if (outcome == 'empty') return http.Response('<Envelope><BrowseResponse/></Envelope>', 200);
          final code = outcome == 'different fault' ? 501 : 701;
          return http.Response('<Envelope><Fault><detail><UPnPError><errorCode>$code</errorCode>'
              '</UPnPError></detail></Fault></Envelope>', 500);
        }));
        final directory = ContentDirectory(soap, UpnpService(deviceUdn: 'uuid:library',
            serviceType: 'urn:schemas-upnp-org:service:ContentDirectory:1', serviceId: 'cd',
            controlUrl: control, scpdUrl: control, eventSubUrl: control));
        fetcher = CacheFetcher(store, route, directoryFor: (home, udn) =>
            home == 'home1' && udn == 'uuid:library' ? directory : null)..allowPreload = true;
        final r = res('saved.flac');
        final entry = QueueEntry(item(r, udn: 'uuid:library', ref: '42'), r);
        final key = CacheStore.keyFor(r.uri)!;
        final requests = <String?>[];
        server.listen((request) async {
          requests.add(request.headers.value('range'));
          if (requests.length == 1) {
            request.response.headers.set('etag', '"same"');
            return prefix(request.response);
          }
          request.response.statusCode = outcome == 'timeout' ? 410 : 404;
          await request.response.close();
        });
        fetcher.current(entry);
        final transfer = (await fetcher.open(entry))!;
        expect(await transfer.read(0, 3).expand((b) => b).toList(), [1, 2, 3]);
        fetcher.current(null);
        await fetcher.saved;
        await store.load();
        final file = store.partial(key)!.file;
        final snapshot = QueueSnapshot(outputId: 'local', entries: [entry], index: 0, position: Duration.zero);
        final restored = QueueSnapshot.decode(snapshot.encode(includeServerUdn: store.enabled))!;
        fetcher.request([restored.entries.single.item]);
        await fetcher.pump();
        await fetcher.saved;
        final confirmed = outcome == 'missing';
        expect(fetcher.isMissing(entry), confirmed);
        expect(file.existsSync(), !confirmed);
        if (outcome == 'no satellite') {
          expect(queries, isEmpty);
        } else {
          expect(queries.single, contains('<ObjectID>42</ObjectID>'));
          expect(queries.single, contains('<BrowseFlag>BrowseMetadata</BrowseFlag>'));
        }
        fetcher.preload([entry]);
        await fetcher.pump();
        expect(requests, [null, 'bytes=3-']);
        if (confirmed) {
          final source = QueuedAudioSource(entry, (e) => e.resource, client, cache: fetcher);
          await expectLater(source.request(), throwsA(isA<HttpException>()));
          expect(source.missing, isTrue);
        }
        await fetcher.load();
        expect(fetcher.wanted.isEmpty, confirmed);
        await store.load();
        expect(store.partial(key)?.bytes, confirmed ? null : 3);
      });
    }

    test('a rejected cache response cannot fall through to a direct stream', () async {
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.statusCode = HttpStatus.unauthorized;
        await request.response.close();
      });
      final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
      await expectLater(source.request(), throwsA(isA<HttpException>()));
      expect(requests, 1);
    });

    for (final clear in [true, false]) {
      test('a retained prefix is reclaimed only on clear or budget pressure (clear: $clear)', () async {
        server.listen((request) => prefix(request.response));
        fetcher.current(track);
        final job = (await fetcher.open(track))!;
        expect(await job.read(0, 3).expand((b) => b).toList(), [1, 2, 3]);
        fetcher.current(null);
        await job.kept;
        await store.trim();
        expect(await job.file.readAsBytes(), [1, 2, 3]);
        expect(store.unpinnedBytes, 3);
        if (clear) {
          expect(await store.clearUnpinned(), 3);
        } else {
          store.budget = 2;
          await store.trim();
        }
        expect(store.bytes, 0);
        expect(await job.file.exists(), isFalse);
      });
    }

    test('a partial preload becomes the playing file and fills three more slots', () async {
      final paths = <String>[];
      final release = Completer<void>();
      final started = Completer<void>();
      server.listen((request) async {
        paths.add(request.uri.path);
        await prefix(request.response);
        if (request.uri.path == '/playing.flac') {
          started.complete();
          await release.future;
        }
        request.response.add([4, 5, 6]);
        await request.response.close();
      });
      fetcher.preload([track]);
      await started.future;
      fetcher.current(track);
      final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
      expect(source.uri.scheme, 'minstrel-cache');
      final first = await source.request(0, 3);
      expect(first.sourceLength, 6);
      expect(await first.stream.expand((b) => b).toList(), [1, 2, 3]);
      final key = CacheStore.keyFor(track.resource.uri)!;
      expect(store.entry(key), isNull);
      fetcher.preload(['one', 'two', 'three', 'four'].map(local));
      final tail = await source.request(2, 6);
      final waiting = tail.stream.expand((b) => b).toList();
      expect(paths, ['/playing.flac']);
      release.complete();
      expect(await waiting, [3, 4, 5, 6]);
      await fetcher.pump();
      expect(paths, ['/playing.flac', '/one', '/two', '/three']);
      expect(store.fileOf(store.entry(key)!).readAsBytesSync(), [1, 2, 3, 4, 5, 6]);
      final back = await source.request(1, 3);
      expect(await back.stream.expand((b) => b).toList(), [2, 3]);
      expect(paths.length, 4);
    });

    test('a suspended preload serves its prefix without a new connection until selected', () async {
      final requests = <String?>[];
      final release = Completer<void>();
      server.listen((request) async {
        requests.add(request.headers.value('range'));
        final response = request.response;
        response.headers.set('etag', '"same"');
        if (requests.length == 1) {
          await prefix(response);
          await release.future;
          response.add([4, 5, 6]);
          await response.close();
        } else {
          await tail(response);
        }
      });
      fetcher.preload([track]);
      await savedPrefix(track);
      fetcher.allowPreload = false;
      expect(fetcher.hasPartial(track), isTrue);
      final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
      expect(await readRange(source, 0, 3), [1, 2, 3]);
      final closed = Completer<void>();
      final waiting = await source.request(0, 6, closed.future);
      final reader = StreamIterator(waiting.stream);
      expect(await reader.moveNext(), isTrue);
      expect(reader.current, [1, 2, 3]);
      final pending = reader.moveNext();
      closed.complete();
      expect(await pending.timeout(const Duration(seconds: 4)), isFalse);
      expect(requests, [null]);
      fetcher.current(track);
      release.complete();
      expect(await readRange(source, 2, 6), [3, 4, 5, 6]);
      expect(requests, [null, 'bytes=3-']);
      await fetcher.pump();
    });

    test('an opt-out prevents a foreground download on cellular', () async {
      fetcher.allowPreload = false;
      expect(await fetcher.open(track), isNull);
      expect(store.bytes, 0);
    });

    test('a native reader occupies the extra slot and its handoff resets the reserve', () async {
      final next = local('next.flac');
      final later = local('later.flac');
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        await prefix(request.response);
      });
      fetcher.current(track);
      final first = (await fetcher.open(track))!;
      fetcher.playbackReserve = const Duration(seconds: 30);
      fetcher.preload([next, later]);
      await fetcher.pump();
      expect(paths, ['/playing.flac'], reason: 'Downloads are serial by default');
      fetcher.parallelDownloads = true;
      fetcher.playbackReserve = const Duration(seconds: 31);
      await savedPrefix(next);
      final prepared = (await fetcher.open(next))!;
      await fetcher.pump();
      expect(paths, ['/playing.flac', '/next.flac']);
      fetcher.current(next);
      fetcher.preload([later]);
      await fetcher.pump();
      expect(first.cancelled, isTrue);
      expect(prepared.cancelled, isFalse);
      expect(paths, ['/playing.flac', '/next.flac']);
      fetcher.current(null);
      await fetcher.saved;
    });

    for (final cause in ['shrinking reserve', 'disabled', 'manual request', 'interruption']) {
      test('one adaptive preload yields to $cause and reuses its prefix', () async {
        final next = local('next.flac');
        final manual = local('manual.flac');
        final paths = <String>[];
        late Socket socket;
        server.listen((request) async {
          final response = request.response;
          final path = request.uri.path;
          paths.add(path);
          response.headers.set('etag', '"same"');
          if (path == '/playing.flac') {
            if (request.headers.value('range') != null) return tail(response);
            socket = await prefixSocket(response);
          } else if (path == '/next.flac') {
            if (request.headers.value('range') == null) return prefix(response);
            expect(request.headers.value('range'), 'bytes=3-');
            return tail(response);
          } else {
            response.add([7, 8, 9]);
            await response.close();
          }
        });
        fetcher.preload([track]);
        await savedPrefix(track);
        addTearDown(() => socket.destroy());
        fetcher.current(track);
        final playing = (await fetcher.open(track))!;
        fetcher.parallelDownloads = true;
        fetcher.preload([next, local('later.flac')]);
        fetcher.playbackReserve = const Duration(seconds: 20);
        await fetcher.pump();
        expect(paths, ['/playing.flac']);
        fetcher.playbackReserve = const Duration(seconds: 24);
        final file = await savedPrefix(next);
        expect(paths, ['/playing.flac', '/next.flac']);
        switch (cause) {
          case 'manual request':
            fetcher.request([manual.item], pin: true);
          case 'interruption':
            socket.destroy();
            expect(await playing.kept, isTrue);
          default:
            if (cause == 'disabled') {
              fetcher.parallelDownloads = false;
            } else {
              fetcher.playbackReserve = const Duration(seconds: 21);
              fetcher.playbackReserve = const Duration(seconds: 19);
            }
            await fetcher.pump();
            expect(await file.readAsBytes(), [1, 2, 3]);
            expect(paths, ['/playing.flac', '/next.flac']);
            fetcher.parallelDownloads = true;
            fetcher.playbackReserve = const Duration(seconds: 25);
        }
        await fetcher.pump();
        expect(paths, [
          '/playing.flac', '/next.flac',
          if (cause == 'manual request') '/manual.flac',
          if (cause == 'interruption') '/playing.flac',
          '/next.flac', '/later.flac',
        ]);
        final kept = store.entry(CacheStore.keyFor(next.resource.uri)!)!;
        expect(await store.fileOf(kept).readAsBytes(), [1, 2, 3, 4, 5, 6]);
        expect(playing.cancelled, isFalse);
        fetcher.current(null);
        await fetcher.saved;
      });
    }

    for (final replace in [false, true]) {
      test('offline preload keeps the prefix until the next eligible window (replace: $replace)', () async {
        final requests = <String?>[];
        final started = Completer<void>();
        server.listen((request) async {
          requests.add(request.headers.value('range'));
          final response = request.response;
          response.headers.set('etag', '"same"');
          if (requests.length == 1) {
            await prefix(response);
            started.complete();
            return;
          }
          if (!replace) return tail(response);
          response.add([4, 5, 6]);
          await response.close();
        });
        fetcher.preload([track]);
        await started.future;
        final tmp = await savedPrefix(track);
        fetcher.allowPreload = false;
        await Future<void>.delayed(const Duration(milliseconds: 600));
        expect(requests, [null]);
        expect(store.bytes, 3);
        final next = replace ? local('different.flac') : track;
        fetcher.allowPreload = true;
        fetcher.preload([next]);
        await fetcher.pump();
        expect(requests, [null, replace ? null : 'bytes=3-']);
        final kept = store.entry(CacheStore.keyFor(next.resource.uri)!)!;
        expect(await store.fileOf(kept).readAsBytes(), [if (!replace) ...[1, 2, 3], 4, 5, 6]);
        expect(tmp.existsSync(), replace);
        if (replace) expect(await tmp.readAsBytes(), [1, 2, 3]);
      });
    }

    test('a stalled response resumes at the first missing byte with one writer', () async {
      final requests = <String?>[];
      final release = Completer<void>();
      server.listen((request) async {
        requests.add(request.headers.value('range'));
        final response = request.response;
        response.headers.set('etag', '"version"');
        if (requests.length == 1) {
          await prefix(response);
          await release.future;
          return;
        }
        expect(request.headers.value('if-range'), '"version"');
        await tail(response);
      });
      final job = ProgressiveDownload(track.resource.uri, File('${root.path}/silent'), 100,
          timeout: const Duration(milliseconds: 350))..promote();
      addTearDown(job.cancel);
      job.kept = job.write();
      expect(await job.ready, isTrue);
      expect(await job.read(0, 6).expand((b) => b).toList(), [1, 2, 3, 4, 5, 6]);
      expect(await job.kept, isTrue);
      release.complete();
      expect(requests, [null, 'bytes=3-']);
    });

    for (final outcome in ['same', 'new digest', 'new tag', 'no digest', 'bad body']) {
      test('resuming a saved prefix verifies the representation ($outcome)', () async {
        const original = [1, 2, 3, 4, 5, 6];
        const changed = [1, 2, 3, 7, 8, 9];
        final key = CacheStore.keyFor(track.resource.uri)!;
        final requests = <String?>[];
        server.listen((request) async {
          final response = request.response;
          expect(request.headers.value('want-repr-digest'), 'sha-256=10');
          requests.add(request.headers.value('range'));
          final retry = requests.length > 1;
          final next = retry && outcome == 'new digest';
          if (outcome != 'same') {
            response.headers.set('etag', retry && outcome == 'new tag' ? '"new"' : '"old"');
          }
          if (!retry || outcome != 'no digest') {
            final hash = sha256.convert(next ? changed : original);
            response.headers.set('repr-digest', 'sha-256=:${base64.encode(hash.bytes)}:');
          }
          if (!retry) return prefix(response);
          expect(request.headers.value('if-range'), outcome == 'same' ? null : '"old"');
          response.statusCode = HttpStatus.partialContent;
          response.headers.set('content-range', 'bytes 3-5/6');
          response.add((next || outcome == 'bad body' ? changed : original).sublist(3));
          await response.close();
        });
        fetcher.current(track);
        final first = (await fetcher.open(track))!;
        expect(await first.read(0, 3).expand((b) => b).toList(), [1, 2, 3]);
        fetcher.current(null);
        await fetcher.saved;
        await store.load();
        final pending = store.partial(key)!;
        expect(pending.digest, sha256.convert(original).toString());
        fetcher.current(track);
        final resumed = (await fetcher.open(track))!;
        final suffix = resumed.read(3, 6).expand((b) => b).toList();
        if (outcome == 'same') {
          expect(await suffix, [4, 5, 6]);
        } else {
          await expectLater(suffix, throwsA(isA<HttpException>()));
        }
        expect(await resumed.kept, outcome == 'same');
        expect(requests, [null, 'bytes=3-']);
        await store.load();
        expect(store.partial(key), isNull);
        if (outcome == 'same') {
          expect(await store.fileOf(store.entry(key)!).readAsBytes(), original);
        } else {
          expect(store.entry(key), isNull);
          expect(await pending.file.readAsBytes(), outcome == 'bad body' ? changed : original.take(3));
          expect(store.bytes, outcome == 'bad body' ? 6 : 3);
          await store.clearUnpinned();
          expect(await pending.file.exists(), isFalse);
        }
      });
    }

    for (final changed in [false, true]) {
      test('a weak validator requires a full replay with identical bytes (changed: $changed)', () async {
        var requests = 0;
        server.listen((request) async {
          final response = request.response;
          expect(request.headers.value('range'), isNull);
          response.headers.set('etag', 'W/"weak"');
          if (++requests == 1) {
            await prefix(response);
            return;
          }
          response.add([1, 2, changed ? 0 : 3, 4, 5, 6]);
          await response.close();
        });
        final job = ProgressiveDownload(track.resource.uri, File('${root.path}/replay'), 100,
            timeout: const Duration(milliseconds: 350));
        job.kept = job.write();
        expect(await job.kept, !changed);
        expect(requests, 2);
        expect(await job.file.readAsBytes(), changed ? [1, 2, 3] : [1, 2, 3, 4, 5, 6]);
      });
    }

    test('switching tracks wakes readers and keeps the prefix across a restart', () async {
      final release = Completer<void>();
      final requests = <String?>[];
      server.listen((request) async {
        final response = request.response;
        requests.add(request.headers.value('range'));
        response.headers.set('etag', '"same"');
        if (requests.length == 1) {
          await prefix(response);
          await release.future;
          return;
        }
        expect(request.headers.value('if-range'), '"same"');
        await tail(response);
      });
      fetcher.current(track);
      final job = (await fetcher.open(track))!;
      expect(await job.read(0, 3).expand((b) => b).toList(), [1, 2, 3]);
      final waiting = job.read(3, 6).toList();
      fetcher.current(local('other'));
      release.complete();
      expect(await waiting, isEmpty);
      expect(await job.kept, isFalse);
      expect(store.bytes, 3);
      expect(store.entries, isEmpty);
      fetcher.close();
      await store.load();
      fetcher = CacheFetcher(store, proxy)..preloadCellular = true;
      await fetcher.load();
      expect(store.bytes, 3);
      final source = QueuedAudioSource(track, (e) => e.resource, client, cache: fetcher);
      final response = await source.request(0, 6);
      expect(await response.stream.expand((b) => b).toList(), [1, 2, 3, 4, 5, 6]);
      await fetcher.saved;
      expect(requests, [null, 'bytes=3-']);
      expect(store.bytes, 6);
    });
  });

  group('deferred downloads', () {
    test('only explicit cancellation removes an unsuccessful request', () async {
      downloadWorks = (_) => false;
      home = false;
      fetcher.request([item(res('gone.flac'))]);
      await fetcher.pump();
      await fetcher.saved;
      expect(fetched, hasLength(1));
      expect(fetcher.wanted, hasLength(1));
      fetcher.drop({fetcher.wanted.single.key});
      expect(fetcher.wanted, isEmpty);
    });

    test('a non-I/O failure discards unregistered temporary files and unblocks the worker', () async {
      home = false;
      failNextAdoption();
      // The newest request is handled first.
      fetcher.request([item(res('good.flac')), item(res('bad.flac'))]);
      await fetcher.pump();
      expect(fetched.map((uri) => uri.pathSegments.last), ['bad.flac', 'good.flac']);
      expect(fetcher.fetching, isNull);
      expect(fetcher.wanted.single.key, endsWith('bad.flac'));
      expect(store.entry('192.168.1.9:9790/good.flac'), isNotNull);
      expect(store.dir.listSync().where((file) => file.uri.pathSegments.last.startsWith('partial-')), isEmpty);
    });

    test('a failure does not stop the ones behind it', () async {
      home = false;
      downloadWorks = (from) => !from.path.endsWith('bad.flac');
      fetcher.request([item(res('bad.flac')), item(res('good.flac'))]);
      await fetcher.pump();
      expect(store.entry('192.168.1.9:9790/good.flac'), isNotNull);
      expect(fetched, hasLength(2));
      expect(fetcher.wanted.single.key, endsWith('bad.flac'));
      expect(fetched.where((u) => u.path.endsWith('good.flac')), hasLength(1));
    });
  });

  test('only so many wishes are kept', () async {
    home = false;
    for (var i = 0; i < CacheFetcher.maxWanted + 5; i++) {
      await play('track$i.flac');
    }
    expect(fetcher.wanted, hasLength(CacheFetcher.maxWanted));
    expect(fetcher.wanted.first.key, endsWith('track${CacheFetcher.maxWanted + 4}.flac'));
  });
}
