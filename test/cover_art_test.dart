import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:minstrel/app_services.dart';
import 'package:minstrel/cache/artwork_cache.dart';
import 'package:minstrel/cache/cache_fetcher.dart';
import 'package:minstrel/cache/cache_store.dart';
import 'package:minstrel/car/car_library.dart';
import 'package:minstrel/car/car_services.dart';
import 'package:minstrel/car/carplay.dart';
import 'package:minstrel/folder_shortcuts.dart';
import 'package:minstrel/widgets/cover_art.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'http_binding.dart';
import 'library_fixtures.dart' show CarTestPlayer, MemoryHistory, container, didl, track;

// A 50-pixel blue square. Rendering a frame exercises the real image decoder.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAADIAAAAyCAYAAAAeP4ixAAAASElEQVR42u3PMQ0AMAgA'
  'sGFjL/4tYQU08JLWQSN/9TsgRERERERERERERERERERERERERERERERERERERERERERERE'
  'REREQ2BgNuaUcSjuqqAAAAAElFTkSuQmCC',
);

void main() {
  HttpBinding();
  late HttpServer server;
  final requests = <String>[];
  final methods = <String>[];
  final wants = <String?>[];
  final conditions = <String?>[];
  final headers = <String, String>{};
  List<int> image = _png;
  // A null response simulates a socket closing before the HTTP status arrives.
  final replies = <String, List<int?>>{};
  final active = <int, int>{};
  final peak = <int, int>{};
  Completer<void>? release;
  Completer<void>? received;
  final decoded = find.byWidgetPredicate((w) => w is RawImage && w.image != null);

  Future<HttpServer> startServer() async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = origin.port;
    active[port] = 0;
    peak[port] = 0;
    origin.listen((request) async {
      final path = request.uri.path;
      requests.add(path);
      if (received?.isCompleted == false) received!.complete();
      methods.add(request.method);
      wants.add(request.headers.value('want-repr-digest'));
      conditions.add(request.headers.value(HttpHeaders.ifNoneMatchHeader));
      active[port] = active[port]! + 1;
      peak[port] = math.max(peak[port]!, active[port]!);
      try {
        await release?.future;
        final statuses = replies[path] ?? const [200];
        final status = statuses.length > 1 ? statuses.removeAt(0) : statuses.single;
        final response = request.response;
        response.persistentConnection = false;
        if (status == null) {
          (await response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        response.statusCode = status;
        headers.forEach((name, value) => response.headers.set(name, value));
        if (status == 200) {
          response.headers.contentType = ContentType('image', 'png');
          response.contentLength = image.length;
          if (request.method != 'HEAD') response.add(image);
        }
        await response.close();
      } finally {
        active[port] = active[port]! - 1;
      }
    });
    addTearDown(() => origin.close(force: true));
    return origin;
  }

  setUp(() async {
    requests.clear();
    received = null;
    methods.clear();
    wants.clear();
    conditions.clear();
    headers.clear();
    image = _png;
    replies.clear();
    active.clear();
    peak.clear();
    server = await startServer();
  });

  Uri url(String path, [HttpServer? origin]) => Uri.http('127.0.0.1:${(origin ?? server).port}', path);

  Future<void> show(WidgetTester tester, Widget content) =>
      tester.pumpWidget(MaterialApp(home: Center(child: content)));

  // Socket I/O and PNG decoding use real time; widget retry timers use pump.
  Future<void> until(WidgetTester tester, bool Function() ready, {Duration step = Duration.zero}) async {
    final elapsed = Stopwatch()..start();
    do {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(step);
      if (ready()) return;
    } while (elapsed.elapsed < const Duration(seconds: 8));
    fail('Timed out waiting for artwork; requests: $requests, active: $active, decoded: ${decoded.evaluate().length}');
  }

  Future<void> waitForResponse(WidgetTester tester, int count) async {
    await until(tester, () => requests.length == count &&
        active.values.every((n) => n == 0) && tester.binding.imageCache.pendingImageCount == 0);
    await tester.pump(); // Paint the error and arm any retry before advancing.
  }

  Widget covers(Iterable<Uri> urls) => Wrap(children: [for (final uri in urls) CoverArt(uri)]);

  Future<void> displayBurst(WidgetTester tester, List<Uri> urls, bool Function() admitted) async {
    release = Completer<void>();
    try {
      await show(tester, covers(urls));
      await until(tester, admitted);
    } finally {
      release!.complete();
      release = null;
    }
    await until(tester, () => decoded.evaluate().length == urls.length);
  }

  group('persistent artwork', () {
    late Directory root;
    late Directory folder;
    late CacheStore store;
    Stream<File> images() => folder.list().where((e) => e.path.endsWith('.art')).cast<File>();
    const changed = 'Tue, 01 Dec 2026 10:00:00 GMT';
    const original = 'Mon, 30 Nov 2026 10:00:00 GMT';
    final other = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );

    Future<void> restart({int budget = 1024 * 1024, HomeProxy? proxy}) async {
      await artworkCache.store?.flushArtwork();
      store = CacheStore(folder, space: () async => null)..budget = budget;
      await store.load();
      artworkCache = ArtworkCache(
        store: store,
        proxy: proxy,
        resolveHome: (uri) => uri.pathSegments[1] == 'removed' ? null : uri.replace(port: server.port),
      );
    }

    Future<List<int>> read(Uri uri) async {
      final data = await artworkCache.load(artworkCache.imageKey(uri));
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    }

    setUp(() async {
      root = await Directory.systemTemp.createTemp('minstrel-art-');
      folder = Directory('${root.path}/music-cache');
      final previous = artworkCache;
      addTearDown(() async {
        store.dispose();
        artworkCache = previous;
        await root.delete(recursive: true);
      });
      await restart();
    });

    testWidgets('a grid of covers is saved in one delayed artwork index without a music index', (tester) async {
      final index = File('${folder.path}/artwork-index.json');
      final urls = List.generate(16, (i) => url('/grid-$i'));
      await tester.runAsync(() => Future.wait(urls.map(read)));
      expect(index.existsSync(), isFalse);
      await until(tester, index.existsSync);
      expect(jsonDecode(index.readAsStringSync()), hasLength(urls.length));
      expect(File('${folder.path}/index.json').existsSync(), isFalse);
    });

    Future<HomeProxy> startCarArtwork() async {
      final proxy = HomeProxy();
      await proxy.start(port: 0);
      addTearDown(proxy.close);
      await restart(proxy: proxy);
      return proxy;
    }

    test('phone, CarPlay, Android Auto and Now Playing share server and track images across restarts', () async {
      final proxy = await startCarArtwork();
      final uri = url('/h/first/u/server/icon').replace(query: 'key=secret');
      final player = CarTestPlayer();
      addTearDown(player.dispose);
      player.loadTracks(didl([track('1', 'First'), track('2', 'Second', artwork: uri)]).cast<DidlItem>());
      player.report(1);
      final registry = DeviceRegistry(MockClient((request) async {
        if (request.method == 'POST') {
          final metadata = request.body.contains('BrowseMetadata');
          final result = metadata ? container('albums', 'Albums', tags: '<upnp:albumArtURI>$uri</upnp:albumArtURI>') : '';
          return http.Response('<Envelope><BrowseResponse><Result><![CDATA[${wrapDidlLite(result)}]]></Result>'
              '<TotalMatches>${metadata ? 1 : 0}</TotalMatches></BrowseResponse></Envelope>', 200);
        }
        return http.Response(
          '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
          '<UDN>uuid:music</UDN><friendlyName>Music</friendlyName><iconList>'
          '<icon><mimetype>image/jpeg</mimetype><url>other.jpg</url></icon>'
          '<icon><mimetype>image/png</mimetype><url>icon?key=secret</url></icon></iconList>'
          '<serviceList><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>'
          '<controlURL>cds</controlURL></service></serviceList></device></root>', 200);
      }));
      addTearDown(registry.dispose);
      expect(await registry.setHomeServers('first', 'Home', [uri.resolve('description.xml')]), isEmpty);
      final menus = CarLibrary(RegistrySource(registry), PhonePlayer(player), MemoryHistory());
      SharedPreferences.setMockInitialValues({});
      final folders = FolderShortcuts(await SharedPreferences.getInstance(), 'shortcuts');
      addTearDown(folders.dispose);
      await folders.save([(id: 'albums', parent: 'p', title: 'Albums')]);
      menus.folderShortcuts = (udn) => (folders: folders, directory: registry.server(udn)!.contentDirectory);
      final modes = ValueNotifier(false);
      addTearDown(modes.dispose);
      const channel = MethodChannel('org.minstrelplayer/carplay');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() {
        channel.setMethodCallHandler(null);
        messenger.setMockMethodCallHandler(channel, null);
      });
      await CarPlayBridge(menus, player, modes).start();

      Future<Uri> carImage(String id, String title) async {
        final call = MethodCall('children', {'id': id, 'limit': 1});
        final result = await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(call), null);
        final row = (channel.codec.decodeEnvelope(result!) as List).single as Map;
        expect(row['title'], title);
        expect(row['current'], id == CarLibrary.queue);
        final car = Uri.parse(row['art'] as String);
        final android = carMediaItem((await menus.children(id)).last).artUri!;
        expect(android.scheme, 'content');
        expect(android.queryParameters['u'], car.toString());
        expect(car.host, '127.0.0.1');
        expect(car.toString(), isNot(contains('secret')));
        return car;
      }

      final icon = await carImage(CarLibrary.library, 'Music');
      final shortcut = await carImage((await menus.children(CarLibrary.library)).single.id, 'Albums');
      final car = await carImage(CarLibrary.queue, 'Second');
      expect(requests, isEmpty);
      final serverImage = http.get(icon);
      final thumbnail = http.get(car);
      final playing = AppServices.artworkFile(uri);
      expect(await read(uri), _png);
      final response = await thumbnail;
      expect(response.statusCode, 200);
      expect(response.headers['content-type'], startsWith('image/png'));
      expect(response.bodyBytes.take(8), _png.take(8));
      expect((await serverImage).bodyBytes, response.bodyBytes);
      expect((await http.get(shortcut)).bodyBytes, response.bodyBytes);
      expect(requests, [uri.path]);
      final file = await images().single;
      expect(await playing, file.path);
      expect(methods, ['GET']);

      await restart(proxy: proxy);
      final moved = uri.replace(port: 1);
      final again = artworkCache.carUrl(moved)!;
      replies[uri.path] = [503];
      expect((await http.get(again)).bodyBytes, response.bodyBytes);
      expect(await AppServices.artworkFile(moved), file.path);
      expect(methods, ['GET']);
      await store.clear();
      expect((await http.get(again)).statusCode, 404);
      expect(store.artworkPath(moved), isNull);
      expect(methods, ['GET']);
      final fresh = artworkCache.carUrl(moved)!;
      expect(fresh, isNot(again));
      replies.remove(uri.path);
      expect((await http.get(fresh)).statusCode, 200);
      expect(methods, ['GET', 'GET']);
    });

    test('a missing or failed server icon has a local fallback and a later visit can recover', () async {
      await startCarArtwork();
      final fallback = artworkCache.carUrl(null, placeholder: Icons.dns)!;
      final phone = carArt(null, placeholder: Icons.phone_android)!;
      expect(phone.scheme, 'content');
      final device = Uri.parse(phone.queryParameters['u']!);
      expect(device, isNot(fallback));
      final png = (await http.get(fallback)).bodyBytes;
      expect(png.take(8), _png.take(8));
      expect((await http.get(device)).bodyBytes.take(8), _png.take(8));
      expect(requests, isEmpty);
      expect(artworkCache.carUrl(null), isNull);

      final uri = url('/icon');
      replies[uri.path] = [404, 200];
      final failed = artworkCache.carUrl(uri, placeholder: Icons.dns)!;
      expect((await http.get(failed)).bodyBytes, png);
      expect(store.artworkPath(uri), isNull);
      final retry = artworkCache.carUrl(uri, placeholder: Icons.dns)!;
      expect(retry, isNot(failed));
      expect((await http.get(retry)).bodyBytes, isNot(png));
      expect(await read(uri), _png);
      expect(requests, [uri.path, uri.path]);
    });

    test('reuses one download across sizes, restarts and proxy ports, keeping homes and queries separate', () async {
      final uri = url('/h/first/u/server/icon').replace(query: 'key=secret');
      expect(await Future.wait([read(uri), read(uri)]), [_png, _png]);
      await restart();
      expect(await read(uri.replace(port: 1)), _png);
      expect(methods, ['GET']);
      final file = await images().single;
      expect(file.path, isNot(contains('secret')));
      expect(await File('${folder.path}/artwork-index.json').readAsString(), isNot(contains('secret')));
      await read(uri.replace(path: '/h/second/u/server/icon', port: 1));
      await read(uri.replace(query: 'key=other'));
      await expectLater(read(uri.replace(path: '/h/removed/u/server/icon')), throwsA(isA<NetworkImageLoadException>()));
      expect(methods, ['GET', 'GET', 'GET']);
    });

    test('different embedded cover URLs share one file, with independent validation', () async {
      final first = url('/one.jpg');
      final last = url('/two.jpg');
      await read(first);
      await read(last);
      expect(requests, ['/one.jpg', '/two.jpg']);
      expect(await images().length, 1);
      expect(store.bytes, _png.length);
      await restart();
      expect(await read(first), _png);
      expect(await read(last), _png);
      expect(requests, hasLength(2));
      await store.removeArtwork(first);
      expect(await store.readArtwork(first), isNull);
      expect((await store.readArtwork(last))?.bytes, _png);
    });

    test('downloading a pinned album also keeps one shared cover for offline use', () async {
      final proxy = HomeProxy();
      await proxy.start();
      final fetcher = CacheFetcher(store, proxy, keepArtwork: artworkCache.keep,
          download: (uri, file) async {
            await file.writeAsBytes([1, 2]);
            return true;
          });
      addTearDown(() async {
        fetcher.close();
        await fetcher.saved;
        await proxy.close();
      });
      final uri = url('/shared.png');
      final tracks = didl([
        for (final id in ['a', 'b']) track(id, id, artwork: uri),
      ]).whereType<DidlItem>();
      expect(fetcher.request(tracks, pin: true).queued, 2);
      await fetcher.pump();
      await fetcher.saved;
      expect(store.entries, hasLength(2));
      expect(store.pinnedBytes, 4 + _png.length);
      expect(await images().length, 1);
      await restart();
      replies[uri.path] = [503];
      expect(await read(store.entries.first.item.albumArt!), _png);
      expect(requests, ['/shared.png']);
    });

    test('ETag validates with one conditional GET and retains the body on 304', () async {
      headers[HttpHeaders.etagHeader] = '"v1"';
      headers[HttpHeaders.cacheControlHeader] = 'no-cache';
      replies['/album'] = [200, 304, 200];
      final uri = url('/album');
      await read(uri);
      await restart();
      expect(await read(uri), _png);
      image = other;
      headers[HttpHeaders.etagHeader] = '"v2"';
      expect(await read(uri), other);
      expect(methods, ['GET', 'GET', 'GET']);
      expect(conditions, [null, '"v1"', '"v1"']);
    });

    Uri cover(int id) => url('/tracks/$id/picture');

    String digestFor(List<int> data) => 'sha-256=:${base64Encode(sha256.convert(data).bytes)}:';

    test('15 embedded track images share one GET, including an album alias after restart', () async {
      headers['repr-digest'] = 'sha-512=:AA==:, ${digestFor(image)}';
      final urls = List.generate(15, cover);
      final pictures = await Future.wait(urls.map(read));
      expect(pictures, everyElement(orderedEquals(image)));
      expect(methods.where((m) => m == 'GET'), hasLength(1));
      expect(methods.where((m) => m == 'HEAD'), hasLength(14));
      expect(wants, everyElement('sha-256=10'));
      expect(urls.map(store.artworkPath).toSet(), hasLength(1));
      expect(await images().length, 1);
      await restart();
      final away = url('/h/living/u/192.168.1.9:49494/albums/art?key=50');
      expect(await read(away), image);
      expect(methods.last, 'HEAD');
      expect(store.artworkPath(away), store.artworkPath(urls.first));
      expect(methods.where((m) => m == 'GET'), hasLength(1));
    });

    test('a different digest overrides identical image size and modification time', () async {
      headers[HttpHeaders.cacheControlHeader] = 'max-age=0';
      headers[HttpHeaders.lastModifiedHeader] = original;
      image = [..._png, 1];
      headers['repr-digest'] = digestFor(image);
      expect(await read(cover(2)), image);
      expect(await read(cover(1)), image);
      image = [..._png, 2];
      headers['repr-digest'] = digestFor(image);
      expect(await read(cover(2)), image);
      expect(methods, ['GET', 'HEAD', 'HEAD', 'GET']);
      expect(store.artworkPath(cover(1)), isNot(store.artworkPath(cover(2))));
    });

    test('a server without digest support needs no extra round trip', () async {
      expect(await read(cover(1)), image);
      expect(await read(cover(2)), image);
      expect(methods, ['GET', 'GET']);
      expect(wants, ['sha-256=10', null]);
    });

    test('a second track picture in the same list needs exactly one additional GET', () async {
      headers['repr-digest'] = digestFor(image);
      expect(await read(cover(1)), _png);
      image = other;
      headers['repr-digest'] = digestFor(image);
      final tracks = List.generate(12, (i) => cover(i + 2));
      expect(await Future.wait(tracks.map(read)), everyElement(orderedEquals(other)));
      expect(methods.where((m) => m == 'GET'), hasLength(2));
      expect(await images().length, 2);
      expect(store.bytes, _png.length + other.length);
      expect(await read(cover(1)), _png);
      await restart();
      for (final track in tracks) {
        await store.removeArtwork(track);
      }
      expect(await images().length, 1);
      expect(await read(cover(1)), _png);
      expect(await read(cover(20)), other);
      expect(methods.where((m) => m == 'GET'), hasLength(3));
    });

    test('combined validators handle 200 and 304 while keeping ETags local to each track', () async {
      headers[HttpHeaders.cacheControlHeader] = 'no-cache';
      headers[HttpHeaders.etagHeader] = '"track-one"';
      headers['repr-digest'] = digestFor(image);
      expect(await read(cover(1)), _png);
      headers[HttpHeaders.etagHeader] = '"track-two"';
      expect(await read(cover(2)), _png);
      await restart();
      // Even if the server responds with 200, HEAD transfers no image body.
      expect(await read(cover(2)), _png);
      replies[cover(1).path] = [304, 200];
      headers[HttpHeaders.etagHeader] = '"track-one"';
      expect(await read(cover(1)), _png);
      expect(methods, ['GET', 'HEAD', 'HEAD', 'HEAD']);
      expect(conditions, [null, null, '"track-two"', '"track-one"']);
      image = other;
      headers[HttpHeaders.etagHeader] = '"changed"';
      headers['repr-digest'] = digestFor(image);
      expect(await read(cover(1)), other);
      expect(await read(cover(1)), other);
      expect(methods.skip(4), ['HEAD', 'GET', 'HEAD']);
      expect(conditions.skip(4), ['"track-one"', null, '"changed"']);
      expect(wants, everyElement('sha-256=10'));
      expect(store.artworkPath(cover(1)), isNot(store.artworkPath(cover(2))));
    });

    test('a matching ETag on a different track URL does not imply matching artwork', () async {
      headers[HttpHeaders.etagHeader] = '"1"';
      expect(await read(cover(1)), _png);
      image = other;
      expect(await read(cover(2)), other);
      expect(await images().length, 2);
      expect(conditions, [null, null]);
    });

    test('a failed HEAD falls back to the original track URL', () async {
      headers['repr-digest'] = digestFor(image);
      await read(cover(1));
      replies[cover(2).path] = [405, 200];
      expect(await read(cover(2)), _png);
      expect(methods, ['GET', 'HEAD', 'GET']);
    });

    test('a racing GET, a malformed digest or no-store cannot poison another ID', () async {
      headers['repr-digest'] = digestFor(other);
      expect(await read(cover(1)), _png);
      image = other;
      expect(await read(cover(2)), other);
      headers['repr-digest'] = 'sha-256=:invalid:';
      expect(await read(cover(3)), other);
      headers['repr-digest'] = digestFor(other);
      headers[HttpHeaders.cacheControlHeader] = 'no-store';
      expect(await read(cover(4)), other);
      expect(store.artworkPath(cover(4)), isNull);
      expect(methods.where((m) => m == 'GET'), hasLength(4));
    });

    test('HEAD compares time and size, accepts a digest, and falls back when unsupported', () async {
      headers[HttpHeaders.cacheControlHeader] = 'max-age=0';
      headers[HttpHeaders.lastModifiedHeader] = original;
      final uri = url('/cover');
      await read(uri);
      expect(await read(uri), _png);
      image = other; // Same timestamp but different length.
      expect(await read(uri), other);
      headers[HttpHeaders.lastModifiedHeader] = changed;
      headers['repr-digest'] = 'sha-256=:one:';
      expect(await read(uri), other);
      headers['repr-digest'] = 'sha-256=:two:';
      expect(await read(uri), other);
      replies['/cover'] = [405, 200];
      expect(await read(uri), other);
      expect(methods, ['GET', 'HEAD', 'HEAD', 'GET', 'HEAD', 'GET', 'HEAD', 'GET', 'HEAD', 'GET']);
    });

    test('does not save relay URLs, no-store responses or malformed images', () async {
      await read(url('/r/token/h/server/image'));
      headers[HttpHeaders.cacheControlHeader] = 'no-store';
      await read(url('/private'));
      headers.clear();
      image = utf8.encode('<html>Login</html>');
      await read(url('/broken'));
      expect(await folder.exists() ? await images().length : 0, 0);
    });

    test('bounds disk use across restarts and refetches an evicted or damaged image', () async {
      final first = url('/first');
      final last = url('/last');
      await read(first);
      final file = await images().single;
      await restart(budget: await file.length());
      image = other;
      await read(last);
      image = _png;
      expect(await file.exists(), isFalse);
      expect(await read(first), _png);
      await file.writeAsBytes([0]);
      expect(await read(first), _png);
      expect(requests, ['/first', '/last', '/first', '/first']);
      expect(await images().length, 1);
    });

    test('a broken replacement or an unavailable satellite leaves the last good cover usable', () async {
      headers[HttpHeaders.cacheControlHeader] = 'no-cache';
      headers[HttpHeaders.lastModifiedHeader] = original;
      final uri = url('/cover');
      await read(uri);
      headers[HttpHeaders.lastModifiedHeader] = changed;
      image = utf8.encode('<html>Login</html>');
      expect(await read(uri), _png);
      for (final status in <int?>[404, 410, 503, null]) {
        replies[uri.path] = [status];
        expect(await read(uri), _png, reason: 'Failed validation with status $status');
      }
      await restart();
      expect(await images().length, 1);
      expect((await store.readArtwork(uri))?.bytes, _png);
      replies.remove(uri.path);
      image = other;
      expect(await read(uri), other);
    });

    for (final digest in [false, true]) {
      test('no-store preserves the previous cover and validator after restart (digest $digest)', () async {
        final uri = cover(1);
        headers[HttpHeaders.cacheControlHeader] = 'no-cache';
        headers[HttpHeaders.etagHeader] = '"v1"';
        if (digest) headers['repr-digest'] = digestFor(image);
        await read(uri);
        headers[HttpHeaders.cacheControlHeader] = 'no-store';
        headers[HttpHeaders.etagHeader] = '"v2"';
        image = other;
        if (digest) headers['repr-digest'] = digestFor(image);
        expect(await read(uri), _png);
        await restart();
        replies[uri.path] = [304];
        expect(await read(uri), _png);
        expect(methods, digest ? ['GET', 'HEAD', 'HEAD'] : ['GET', 'GET', 'GET']);
        expect(conditions, [null, '"v1"', '"v1"']);
        expect((await store.readArtwork(uri))?.bytes, _png);
        expect(await images().length, 1);
      });
    }

    test('clearing while a download is in flight prevents late disk writes', () async {
      final uri = url('/in-flight');
      release = Completer<void>();
      received = Completer<void>();
      final result = read(uri);
      try {
        await received!.future.timeout(const Duration(seconds: 5));
        await store.clear();
      } finally {
        release!.complete();
        release = null;
      }
      await result;
      expect(await images().length, 0);
      await read(uri);
      expect(requests, ['/in-flight', '/in-flight']);
    });

    Future<Uri> staleCover(WidgetTester tester) async {
      final uri = url('/track');
      headers[HttpHeaders.lastModifiedHeader] = original;
      await tester.runAsync(() async {
        await read(uri);
        await restart();
        store.artworkClock = () => DateTime.now().add(const Duration(days: 2));
      });
      return uri;
    }

    // Let disk I/O and Flutter's test clock progress together before
    // the binding checks for outstanding timers.
    Future<void> flushArtwork(WidgetTester tester) async {
      var done = false;
      final saved = store.flushArtwork().whenComplete(() => done = true);
      await until(tester, () => done);
      await saved;
    }

    testWidgets('an unavailable home leaves the last good artwork on screen and on disk', (tester) async {
      final uri = await staleCover(tester);
      replies[uri.path] = [503];
      await show(tester, CoverArt(uri));
      await waitForResponse(tester, 2);
      await until(tester, () => decoded.evaluate().isNotEmpty);
      expect(methods, ['GET', 'HEAD']);
      await flushArtwork(tester);
      expect(await tester.runAsync(() => images().length), 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('stale artwork appears immediately and refreshes both sizes in place', (tester) async {
      final uri = await staleCover(tester);
      image = other;
      headers[HttpHeaders.lastModifiedHeader] = changed;
      final before = artworkCache.imageKey(uri);
      release = Completer<void>();
      try {
        await show(tester, Row(children: [CoverArt(uri), CoverArt(uri, size: 96)]));
        await until(tester, () => decoded.evaluate().length == 2 && methods.length == 2);
        expect(methods, ['GET', 'HEAD']);
      } finally {
        release!.complete();
        release = null;
      }
      await until(tester, () => artworkCache.imageKey(uri) != before && decoded.evaluate().length == 2);
      expect(await tester.runAsync(() => read(uri)), other);
      expect(methods, ['GET', 'HEAD', 'GET']);
      await flushArtwork(tester);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

    testWidgets('clearing the store invalidates decoded artwork on the next visit', (tester) async {
      final uri = url('/icon');
      await show(tester, CoverArt(uri));
      await until(tester, () => decoded.evaluate().isNotEmpty);
      await show(tester, const SizedBox.shrink());
      await tester.runAsync(store.clear);
      expect(store.bytes, 0);
      await show(tester, CoverArt(uri));
      await until(tester, () => decoded.evaluate().isNotEmpty);
      expect(requests, ['/icon', '/icon']);
      await flushArtwork(tester);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  });

  testWidgets('track and album artwork keeps all four corners and its aspect ratio', (tester) async {
    const key = ValueKey('cover');
    for (final (width, height) in [(640, 320), (320, 640), (640, 640)]) {
      image = (await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
        final picture = recorder.endRecording();
        final source = await picture.toImage(width, height).whenComplete(picture.dispose);
        final data = await source.toByteData(format: ui.ImageByteFormat.png).whenComplete(source.dispose);
        return Uint8List.sublistView(data!);
      }))!;
      final uri = url('/cover-$width-$height');
      for (final art in [
        CoverArt.track(uri, hasSubtitle: false),
        CoverArt.track(uri, hasSubtitle: true),
        CoverArt(uri, size: 160),
      ]) {
        await show(tester, RepaintBoundary(key: key, child: art));
        await until(tester, () => decoded.evaluate().isNotEmpty);
        final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
        final bytes = (await tester.runAsync(() async {
          final result = await boundary.toImage();
          return result.toByteData().whenComplete(result.dispose);
        }))!;
        final side = art.size.toInt();
        final x = width < height ? side ~/ 4 : 0;
        final y = width > height ? side ~/ 4 : 0;
        int alpha(int col, int row) => bytes.getUint8(4 * (row * side + col) + 3);
        expect(boundary.size, Size.square(art.size));
        for (final col in [x, side - x - 1]) {
          for (final row in [y, side - y - 1]) {
            expect(alpha(col, row), 255);
          }
        }
        if (x > 0) expect(alpha(x - 1, side ~/ 2), 0);
        if (y > 0) expect(alpha(side ~/ 2, y - 1), 0);
      }
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  for (final status in <int?>[503, null]) {
    testWidgets('a stationary cover recovers after ${status ?? "a dropped connection"}', (tester) async {
      replies['/art'] = [status, 200];
      await show(tester, CoverArt(url('/art')));
      await waitForResponse(tester, 1);
      expect(find.byIcon(Icons.music_note), findsOneWidget);
      await until(tester, () => decoded.evaluate().isNotEmpty, step: const Duration(milliseconds: 100));
      expect(decoded, findsOneWidget);
      expect(find.byIcon(Icons.music_note), findsNothing);
      expect(requests, ['/art', '/art']);
    });
  }

  testWidgets('a healthy origin loads all covers concurrently and reuses their decoded frames', (tester) async {
    final paths = List.generate(16, (i) => '/cover-$i');
    final urls = paths.map((path) => url(path)).toList();
    await displayBurst(tester, urls, () => active[server.port] == urls.length);
    expect(requests, unorderedEquals(paths));

    await show(tester, const SizedBox.shrink());
    await show(tester, covers(urls));
    await tester.pump();
    expect(decoded, findsNWidgets(paths.length));
    expect(requests, unorderedEquals(paths));
  });

  testWidgets('a dropped connection limits only its origin; 404 and 503 leave another port unrestricted', (tester) async {
    final other = (await tester.runAsync(startServer))!;
    replies['/drop'] = [null];
    replies['/missing'] = [404];
    replies['/busy'] = [503];
    await show(tester, covers([url('/drop'), url('/missing', other), url('/busy', other)]));
    await waitForResponse(tester, 3);

    final limited = List.generate(12, (i) => url('/limited-$i'));
    final normal = List.generate(12, (i) => url('/normal-$i', other));
    await displayBurst(tester, [...limited, ...normal],
        () => active[server.port]! >= 4 && active[other.port] == normal.length);
    expect(peak[server.port], 4);
    expect(requests, unorderedEquals([
      '/drop', '/missing', '/busy', ...limited.map((u) => u.path), ...normal.map((u) => u.path),
    ]));
  });

  testWidgets('404 stays a placeholder and a permanently busy server is retried only twice', (tester) async {
    replies['/missing'] = [404];
    replies['/busy'] = [503];
    await show(tester, Row(children: [CoverArt(url('/missing')), CoverArt(url('/busy'))]));
    await waitForResponse(tester, 2);
    for (final count in [3, 4]) {
      await tester.pump(const Duration(seconds: 5));
      await waitForResponse(tester, count);
    }
    await tester.pump(const Duration(minutes: 1));
    expect(tester.binding.imageCache.pendingImageCount, 0);
    expect(find.byIcon(Icons.music_note), findsNWidgets(2));
    expect(requests, unorderedEquals(['/missing', '/busy', '/busy', '/busy']));
  });

  testWidgets('changing the URI and disposing the tile cancel obsolete retries', (tester) async {
    replies['/old'] = [503];
    replies['/new'] = [503];
    await show(tester, CoverArt(url('/old')));
    await waitForResponse(tester, 1);
    await tester.pump(const Duration(milliseconds: 300));
    await show(tester, CoverArt(url('/new')));
    await waitForResponse(tester, 2);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.imageCache.pendingImageCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(minutes: 1));
    expect(requests, ['/old', '/new']);
    expect(tester.takeException(), isNull);
  });
}
