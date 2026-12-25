import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

import 'wiim_server.dart';

/// Renderer-side state shared by the playlist fakes.
class FakeList {
  final ids = <int>[];
  final uris = <int, String>{};
  final metadata = <int, String>{};
  int current = 0;
  String state = 'Stopped';
  bool repeat = false; // OpenHome's own repeat
  int _nextId = 100;
  final calls = <String>[];

  ({String type, String action, String Function(String) arg}) request(http.Request req) {
    final parts = req.headers['SOAPACTION']!.replaceAll('"', '').split('#');
    calls.add(parts.last);
    final body = XmlDocument.parse(req.body);
    String arg(String n) => body.descendantElements.firstWhere((e) => e.name.local == n).innerText;
    return (type: parts.first, action: parts.last, arg: arg);
  }

  String get transportInfo =>
      '<CurrentTransportState>${state == 'Paused' ? 'PAUSED_PLAYBACK' : state.toUpperCase()}</CurrentTransportState>';

  String get positionInfo => '<Track>1</Track><TrackDuration>0:03:00</TrackDuration><RelTime>0:00:10</RelTime>'
      '<TrackURI>${XmlText(uris[current] ?? '').toXmlString()}</TrackURI>';

  int insert(int after, String uri, [String md = '']) {
    final id = _nextId++;
    metadata[id] = md;
    final at = after == 0 ? 0 : ids.indexOf(after) + 1;
    ids.insert(at, id);
    uris[id] = uri;
    return id;
  }

  void remove(int id) {
    final i = ids.indexOf(id);
    ids.remove(id);
    // Like real renderers: deleting the current track moves to the next.
    if (id == current) current = i < ids.length ? ids[i] : 0;
  }

  void step(int delta) {
    final i = ids.indexOf(current) + delta;
    if (i >= 0 && i < ids.length) current = ids[i];
  }

  /// The current track ends; a renderer-held queue moves on by itself.
  void finishTrack() {
    final i = ids.indexOf(current);
    if (i + 1 < ids.length) {
      current = ids[i + 1];
    } else if (repeat && ids.isNotEmpty) {
      current = ids.first;
    } else {
      state = 'Stopped';
    }
  }

  List<String> get order => [for (final id in ids) uris[id]!.split('/').last];
}

http.Response envelope(String action, String serviceType, String out) => http.Response(
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
    '<u:${action}Response xmlns:u="$serviceType">$out</u:${action}Response></s:Body></s:Envelope>',
    200);

String b64(List<int> ids) {
  final d = ByteData(ids.length * 4);
  for (var i = 0; i < ids.length; i++) {
    d.setUint32(i * 4, ids[i]);
  }
  return base64.encode(d.buffer.asUint8List());
}

class FakeOpenHome {
  final list = FakeList();
  int sourceIndex = 0; // starts on Radio
  bool offline = false;

  late final client = MockClient((req) async {
    if (offline) throw http.ClientException('offline');
    final (:type, :action, :arg) = list.request(req);
    var out = '';
    switch (action) {
      case 'DeleteAll':
        list.ids.clear();
        list.current = 0;
        list.state = 'Stopped';
      case 'Insert':
        out = '<NewId>${list.insert(int.parse(arg('AfterId')), arg('Uri'), arg('Metadata'))}</NewId>';
      case 'IdArray':
        out = '<Token>1</Token><Array>${b64(list.ids)}</Array>';
      case 'ReadList':
        final ids = arg('IdList').split(' ').map(int.parse);
        out = '<TrackList>${const HtmlEscape().convert('<TrackList>${[
          for (final id in ids)
            '<Entry><Id>$id</Id><Uri>${list.uris[id]}</Uri>'
                '<Metadata>${const HtmlEscape().convert(list.metadata[id]!)}</Metadata></Entry>'
        ].join()}</TrackList>')}</TrackList>';
      case 'DeleteId':
        list.remove(int.parse(arg('Value')));
      case 'SeekId':
        list.current = int.parse(arg('Value'));
        list.state = 'Playing';
      case 'Play':
        list.state = 'Playing';
      case 'Pause':
        list.state = 'Paused';
      case 'Stop':
        list.state = 'Stopped';
      case 'TransportState':
        out = '<Value>${list.state}</Value>';
      case 'Id':
        out = '<Value>${list.current}</Value>';
      case 'Time':
        out = '<TrackCount>1</TrackCount><Duration>180</Duration><Seconds>10</Seconds>';
      case 'SourceXml':
        out = '<Value>${const HtmlEscape().convert('<SourceList>'
            '<Source><Name>Radio</Name><Type>Radio</Type><Visible>true</Visible></Source>'
            '<Source><Name>Playlist</Name><Type>Playlist</Type><Visible>true</Visible></Source>'
            '</SourceList>')}</Value>';
      case 'SourceIndex':
        out = '<Value>$sourceIndex</Value>';
      case 'SetSourceIndex':
        sourceIndex = int.parse(arg('Value'));
      case 'SetRepeat':
        list.repeat = arg('Value') == 'true';
    }
    return envelope(action, type, out);
  });
}

class FakeStreamMagic {
  final list = FakeList();

  /// The selected input; Play plays the list only on 'Media player'.
  String source = 'Media player';

  late final client = MockClient((req) async {
    final (:type, :action, :arg) = list.request(req);
    var out = '';
    switch (action) {
      case 'DeleteAll':
        list.ids.clear();
        list.current = 0;
      case 'Insert':
        out = '<aNewId>${list.insert(int.parse(arg('aAfterId')), arg('aUri'), arg('aMetaData'))}</aNewId>';
      case 'IdArray':
        out = '<aIdArrayToken>1</aIdArrayToken><aIdArray>${b64(list.ids)}</aIdArray>';
      case 'ReadList':
        // As on the CXNv2: comma-separated ids, 'l'-suffixed in the reply,
        // and metadata trimmed to a <res> with no URL.
        final ids = arg('aIdList').split(',').map(int.parse);
        out = '<aMetaDataList>${const HtmlEscape().convert('<MetaDataList>${[
          for (final id in ids)
            '<Entry><Id>${id}l</Id><Uri>${list.uris[id]}</Uri><MetaData>${const HtmlEscape().convert(
                '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
                'xmlns:dc="http://purl.org/dc/elements/1.1/"><item><dc:title>Stored $id</dc:title>'
                '<res duration="0:03:00.000"></res><upnp:class xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
                'object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>')}</MetaData></Entry>'
        ].join()}</MetaDataList>')}</aMetaDataList>';
      case 'Delete':
        list.remove(int.parse(arg('aId')));
      case 'Play':
        // Observed on a CXNv2: Play from stopped starts at the first entry.
        if (list.state == 'Stopped') list.current = source == 'Media player' ? list.ids.first : -1;
        list.state = 'Playing';
      case 'GetAudioSource':
        out = '<RetAudioSourceValue>$source</RetAudioSourceValue>';
      case 'SetAudioSource':
        source = arg('NewAudioSourceValue');
      case 'Stop':
        list.state = 'Stopped';
      case 'Next':
        list.step(1);
      case 'Previous':
        list.step(-1);
      case 'GetTransportInfo':
        out = list.transportInfo;
      case 'GetPositionInfo':
        out = list.positionInfo;
    }
    return envelope(action, type, out);
  });
}

UpnpService svc(String type) => UpnpService(
    serviceType: type,
    serviceId: '',
    controlUrl: Uri.parse('http://renderer/ctl'),
    eventSubUrl: Uri.parse('http://renderer/evt'),
    scpdUrl: Uri.parse('http://renderer/scpd'));

QueueEntry entry(int n, {String? serverUdn}) {
  final uri = Uri.parse('http://server/track$n.flac');
  return QueueEntry(
    DidlItem(
        serverUdn: serverUdn,
        id: '$n', parentId: '0', title: 'Track $n', upnpClass: 'object.item.audioItem.musicTrack',
        artists: const [], creators: const [], album: null, genre: null, date: null,
        albumArt: null,
        rawXml: '<item id="$n" parentID="0"><dc:title>Track $n</dc:title>'
            '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
            '<upnp:artist role="Composer">Composer $n</upnp:artist>'
            '<res protocolInfo="http-get:*:audio/flac:*">$uri</res></item>',
        resources: [DidlResource(uri: uri)],
        trackNumber: n),
    DidlResource(uri: uri),
  );
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 80));

void main() {
  group('OpenHome', () {
    late FakeOpenHome r;
    late RendererHeldQueue q;
    const reads = ['IdArray', 'ReadList', 'TransportState', 'Id', 'Time'];

    setUp(() {
      r = FakeOpenHome();
      final soap = SoapClient(r.client);
      q = RendererHeldQueue(
        OpenHomeBackend(
          OhPlaylist(soap, svc('urn:av-openhome-org:service:Playlist:1')),
          time: OhTime(soap, svc('urn:av-openhome-org:service:Time:1')),
          product: OhProduct(soap, svc('urn:av-openhome-org:service:Product:1')),
        ),
        pollInterval: const Duration(milliseconds: 10),
      );
    });
    tearDown(() => q.dispose());

    test('loads from the start track, switches to the Playlist source, plays on its own', () async {
      await q.playQueue([entry(1), entry(2), entry(3), entry(4)], startIndex: 1);
      await settle();
      expect(r.sourceIndex, 1, reason: 'switched from Radio to Playlist');
      expect(r.list.order, ['track2.flac', 'track3.flac', 'track4.flac']);
      expect(q.index, 1);
      expect(q.heldByRenderer, isTrue);

      final seeksBefore = r.list.calls.where((c) => c == 'SeekId').length;
      r.list.finishTrack();
      await settle();
      expect(q.index, 2, reason: 'followed the renderer');
      expect(r.list.calls.where((c) => c == 'SeekId').length, seeksBefore,
          reason: 'the renderer advanced without help');
    });

    test('skip within the loaded list uses SeekId; going back before it reloads', () async {
      await q.playQueue([entry(1), entry(2), entry(3)], startIndex: 1);
      await settle();
      await q.skipTo(2);
      expect(r.list.uris[r.list.current], endsWith('track3.flac'));
      expect(r.list.calls.where((c) => c == 'DeleteAll'), hasLength(1));

      await q.skipTo(0);
      await settle();
      expect(r.list.calls.where((c) => c == 'DeleteAll'), hasLength(2));
      expect(r.list.order, ['track1.flac', 'track2.flac', 'track3.flac']);
      expect(q.index, 0);
    });

    test('play next, add to queue, remove and move reach the renderer', () async {
      await q.playQueue([entry(1), entry(2), entry(3)]);
      await settle();
      await q.insert(1, [entry(9)]); // play next
      await q.insert(q.queue.length, [entry(7)]); // add to queue
      expect(r.list.order, ['track1.flac', 'track9.flac', 'track2.flac', 'track3.flac', 'track7.flac']);
      await q.removeAt(2);
      expect(r.list.order, ['track1.flac', 'track9.flac', 'track3.flac', 'track7.flac']);
      await q.move(3, 1);
      expect(r.list.order, ['track1.flac', 'track7.flac', 'track9.flac', 'track3.flac']);
      expect(q.queue.map((e) => e.item.id), ['1', '7', '9', '3']);
      expect(q.index, 0);

      r.list.finishTrack();
      await settle();
      expect(q.index, 1, reason: 'renderer moved on to the moved track');
    });

    test('edits before the loaded part stay on the phone', () async {
      await q.playQueue([entry(1), entry(2), entry(3)], startIndex: 2);
      await settle();
      expect(r.list.order, ['track3.flac']);
      await q.insert(0, [entry(8)]);
      expect(r.list.order, ['track3.flac']);
      expect(q.index, 3);
      await q.removeAt(1);
      expect(q.index, 2);
      await q.skipTo(0);
      await settle();
      expect(r.list.order, ['track8.flac', 'track2.flac', 'track3.flac']);
    });

    test('edits made while the list is still being loaded land in order', () async {
      final many = [for (var i = 1; i <= 20; i++) entry(i)];
      await q.playQueue(many);
      await q.insert(1, [entry(99)]); // races the background fill
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(r.list.order.take(3), ['track1.flac', 'track99.flac', 'track2.flac']);
      expect(r.list.order, hasLength(21));
    });

    test('after an app restart, a new session picks up the running queue', () async {
      final saved = [entry(1), entry(2), entry(3)];
      await q.playQueue(saved, startIndex: 1);
      await settle();
      r.list.finishTrack(); // renderer moves to track 3 while the app is gone
      await q.dispose();

      final again = RendererHeldQueue(q.backend, pollInterval: const Duration(milliseconds: 10));
      addTearDown(again.dispose);
      expect(await again.attach(saved), isTrue);
      expect(again.importedQueue, isFalse);
      expect(again.queue.map((e) => e.item.id), ['1', '2', '3'], reason: 'saved copy, all of it');
      expect(again.index, 2);
      expect(again.queue[2].item, same(saved[2].item), reason: 'the saved copy, not a re-parse');
      expect(r.list.calls.where((c) => c == 'DeleteAll'), hasLength(1), reason: 'not reloaded');
    });

    test('reconnecting fills the missing tail of an active OpenHome queue without restarting', () async {
      final saved = [entry(1), entry(2), entry(3)];
      r.list.current = r.list.insert(0, saved[1].resource.uri.toString(), saved[1].didl);
      r.list.state = 'Playing';
      expect(await q.attach(saved), isTrue);
      await settle();
      expect(q.index, 1);
      expect(r.list.order, ['track2.flac', 'track3.flac']);
      expect(r.list.calls.where((c) => c == 'Insert'), hasLength(1));
      expect(r.list.calls, everyElement(isIn([...reads, 'Insert'])));
      r.list.finishTrack();
      await settle();
      expect(q.index, 2);
    });

    test('a different OpenHome list stays read-only through network loss', () async {
      final other = entry(1);
      r.list.current = r.list.insert(0, other.resource.uri.toString(), other.didl);
      r.list.state = 'Playing';
      expect(await q.attach([entry(2), entry(3)]), isTrue);
      final lost = q.status.firstWhere((status) => status.connectionLost);
      r.offline = true;
      expect((await lost).index, 0);
      final recovered = q.status.firstWhere((status) => !status.connectionLost);
      r.offline = false;
      expect((await recovered).state, TransportState.playing);
      expect(r.list.order, ['track1.flac']);
      expect(r.list.calls, everyElement(isIn(reads)));
    });

    for (final stopped in [true, false]) {
      test('a saved OpenHome slice stays read-only with ${stopped ? 'a stopped track' : 'no current match'}', () async {
        final saved = [entry(1), entry(2)];
        final id = r.list.insert(0, saved.first.resource.uri.toString(), saved.first.didl);
        r.list.current = stopped ? id : 0;
        r.list.state = stopped ? 'Stopped' : 'Playing';
        expect(await q.attach(saved), isTrue);
        await settle();
        expect(r.list.order, ['track1.flac']);
        expect(r.list.calls, everyElement(isIn(reads)));
      });
    }

    test('without a saved queue, the renderer list is used as is', () async {
      await q.playQueue([entry(1), entry(2)]);
      await settle();
      final other = RendererHeldQueue(q.backend, pollInterval: const Duration(milliseconds: 10));
      addTearDown(other.dispose);
      expect(await other.attach(const []), isTrue);
      expect(other.queue.map((e) => e.item.title), ['Track 1', 'Track 2']);
      expect(other.queue[0].resource.uri.toString(), 'http://server/track1.flac');
    });

    test('a list changed by another app wins over the saved queue', () async {
      await q.playQueue([entry(1), entry(2)]);
      await settle();
      r.list.insert(r.list.ids.last, 'http://server/other.flac', '');
      final again = RendererHeldQueue(q.backend, pollInterval: const Duration(milliseconds: 10));
      addTearDown(again.dispose);
      expect(await again.attach([entry(1), entry(2)]), isTrue);
      expect(again.importedQueue, isTrue);
      expect(again.queue, hasLength(3));
      expect(again.queue.last.item.title, 'other', reason: 'title from the URL');
      await again.playQueue([entry(1)]);
      expect(again.importedQueue, isFalse);
    });

    test('reorder keeps the current track playing and puts the rest in the new order', () async {
      final e = [entry(1), entry(2), entry(3), entry(4)];
      await q.playQueue(e, startIndex: 1);
      await settle();
      final playing = r.list.current;
      await q.reorder([e[1], e[3], e[0], e[2]], 0);
      await settle();
      expect(r.list.current, playing, reason: 'never interrupted');
      expect(r.list.order, ['track2.flac', 'track4.flac', 'track1.flac', 'track3.flac']);
      expect(q.index, 0);
      expect(r.list.calls.where((c) => c == 'DeleteAll'), hasLength(1), reason: 'only the first load');

      r.list.finishTrack();
      await settle();
      expect(q.index, 1);
      expect(q.queue[q.index].item.id, '4');
    });

    test('repeat all: puts back the tracks before the start, and the renderer goes round', () async {
      await q.playQueue([entry(1), entry(2), entry(3)], startIndex: 1);
      await settle();
      await q.setRepeat(QueueRepeat.all);
      await settle();
      expect(r.list.repeat, isTrue);
      expect(r.list.order, ['track1.flac', 'track2.flac', 'track3.flac']);
      expect(q.index, 1);
      r.list.finishTrack();
      await settle();
      r.list.finishTrack();
      await settle();
      expect(q.index, 0, reason: 'round to the first');
    });

    test('repeat one: goes back when the renderer moves on, but skipping still moves on', () async {
      await q.playQueue([entry(1), entry(2), entry(3)]);
      await settle();
      await q.setRepeat(QueueRepeat.one);
      expect(r.list.repeat, isFalse);
      r.list.finishTrack();
      await settle();
      expect(q.index, 0);
      expect(r.list.uris[r.list.current], endsWith('track1.flac'));

      await q.skipTo(1);
      await settle();
      expect(q.index, 1);
      expect(r.list.uris[r.list.current], endsWith('track2.flac'));
    });

    test('repeat one on the last track starts it again when the renderer stops', () async {
      await q.playQueue([entry(1), entry(2)], startIndex: 1);
      await settle();
      await q.setRepeat(QueueRepeat.one);
      r.list.finishTrack(); // stops: end of list
      await settle();
      expect(r.list.state, 'Playing');
      expect(q.index, 1);
    });

    test('a stop from the app is not the end of the list', () async {
      await q.playQueue([entry(1), entry(2)], startIndex: 1);
      await settle();
      await q.setRepeat(QueueRepeat.one);
      await q.stop();
      await settle();
      expect(r.list.state, 'Stopped');
    });

    test('notices another control point replacing the playlist', () async {
      await q.playQueue([entry(1), entry(2)]);
      await settle();
      r.list.current = 9999;
      await settle();
      expect(q.current.detached, isTrue);
    });
  });

  group('PlaylistExtension (StreamMagic)', () {
    late FakeStreamMagic r;
    late RendererHeldQueue q;

    setUp(() {
      r = FakeStreamMagic();
      final soap = SoapClient(r.client);
      q = RendererHeldQueue(
        PlaylistExtensionBackend(
          PlaylistExtension(soap, svc('urn:UuVol-com:service:PlaylistExtension:1')),
          AVTransport(soap, svc('urn:schemas-upnp-org:service:AVTransport:1')),
          control: StreamMagicControl(soap, svc('urn:UuVol-com:service:UuVolControl:5')),
        ),
        pollInterval: const Duration(milliseconds: 10),
      );
    });
    tearDown(() => q.dispose());

    test('switches back from Spotify Connect to the media player', () async {
      r.source = 'Other';
      await q.playQueue([entry(1), entry(2)]);
      await settle();
      expect(r.source, 'Media player');
      expect(r.list.uris[r.list.current], endsWith('track1.flac'));
    });

    test('starts at the requested track and follows by URI', () async {
      await q.playQueue([entry(1), entry(2), entry(3)], startIndex: 1);
      await settle();
      expect(r.list.uris[r.list.current], endsWith('track2.flac'));
      r.list.finishTrack();
      await settle();
      expect(q.index, 2);
      expect(r.list.calls, isNot(contains('Seek')), reason: 'TRACK_NR seek is unreliable');
    });

    test('picks up a running queue from the trimmed metadata the CXNv2 stores', () async {
      await q.playQueue([entry(1), entry(2)]);
      await settle();
      final other = RendererHeldQueue(q.backend, pollInterval: const Duration(milliseconds: 10));
      addTearDown(other.dispose);
      expect(await other.attach(const []), isTrue);
      expect(other.queue.map((e) => e.item.title), ['Stored 100', 'Stored 101']);
      expect(other.queue[0].resource.duration, const Duration(minutes: 3));
      expect(other.queue[1].resource.uri.toString(), 'http://server/track2.flac');
    });

    test('sends picked-up tracks back with metadata the CXNv2 can read', () {
      const stored = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
          'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
          '<item><upnp:album>Richter Edition</upnp:album><res duration="0:04:10.000"></res>'
          '<dc:title>Etude</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>';
      final e = queueEntryFromMetadata(Uri.parse('http://server/08%20Etude.flac'), stored);
      expect(e.resource.formatLabel, 'FLAC');
      final res = XmlDocument.parse(e.item.toDidlLite()).findAllElements('res').single;
      expect(res.innerText, 'http://server/08%20Etude.flac');
      expect(res.getAttribute('protocolInfo'), 'http-get:*:audio/flac:*');
      expect(res.getAttribute('duration'), '0:04:10');
      expect(e.item.album, 'Richter Edition');
    });

    test('recovers tracks whose metadata the CXNv2 already mangled into the title', () {
      const inner = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
          'xmlns:dc="http://purl.org/dc/elements/1.1/"><item><res duration="0:03:14.000"></res>'
          '<dc:title>Chapter 1</dc:title><upnp:class xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
          'object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>';
      final mangled = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
          'xmlns:dc="http://purl.org/dc/elements/1.1/"><item><res duration="0:00:00.000"></res>'
          '<dc:title>${const HtmlEscape(HtmlEscapeMode.element).convert(inner)}</dc:title></item></DIDL-Lite>';
      final e = queueEntryFromMetadata(Uri.parse('http://server/ch1.mp3'), mangled);
      expect(e.item.title, 'Chapter 1');
      expect(e.resource.duration, const Duration(minutes: 3, seconds: 14));
      expect(e.resource.mimeType, 'audio/mpeg');
    });

    test('repeat all: the app starts the list again when the renderer stops at its end', () async {
      await q.playQueue([entry(1), entry(2)]);
      await settle();
      await q.setRepeat(QueueRepeat.all);
      r.list.finishTrack();
      await settle();
      r.list.finishTrack(); // CXN has no repeat: stops
      await settle();
      expect(r.list.state, 'Playing');
      expect(q.index, 0);
      expect(r.list.uris[r.list.current], endsWith('track1.flac'));
    });

    test('short jumps step with Next/Previous', () async {
      await q.playQueue([entry(1), entry(2), entry(3), entry(4)]);
      await settle();
      await q.skipTo(2);
      expect(r.list.uris[r.list.current], endsWith('track3.flac'));
      await q.skipTo(1);
      expect(r.list.uris[r.list.current], endsWith('track2.flac'));
      expect(r.list.calls.where((c) => c == 'DeleteAll'), hasLength(1));
    });
  });

  group('WiiM PlayQueue', () {
    const reads = ['BrowseQueue', 'GetQueueIndex', 'GetTransportInfo', 'GetPositionInfo', 'GetQueueLoopMode'];
    const transportStates = {
      'STOPPED': TransportState.stopped,
      'PAUSED_PLAYBACK': TransportState.paused,
      'NO_MEDIA_PRESENT': TransportState.noMediaPresent,
      'VENDOR_STATUS': TransportState.unknown,
      'TRANSITIONING': TransportState.transitioning,
      'PLAYING': TransportState.playing,
    };
    final droppedRequests = <String>[];
    const service = 'urn:schemas-wiimu-com:service:PlayQueue:1';
    const actions = ['CreateQueue', 'BrowseQueue', 'GetQueueIndex', 'PlayQueueWithIndex', 'SetQueueLoopMode', 'GetQueueLoopMode',
      'AppendTracksInQueueEx', 'MoveTracksInQueue', 'RemoveTracksInQueue', 'DeleteQueue'];
    late FakeList list;
    late MediaRenderer renderer;
    late String context;
    late bool incomplete, missing, mismatch, legacy, offline, losePlayReply, slowUpload;
    late int mode;
    late List<int> original;
    String? advanceAfterTransport;
    final tracksById = <int, XmlElement>{};
    late MockClient client;

    MediaRenderer wiimAt(String host) {
      final device = UpnpDevice(
        udn: 'uuid:wiim', deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
        friendlyName: 'WiiM Ultra', manufacturer: 'Linkplay Technology Inc.', modelName: 'WiiM Ultra Receiver',
        location: Uri.parse('http://$host/description.xml'), icons: const [],
        services: [svc('urn:schemas-upnp-org:service:AVTransport:1'), svc(service)],
      );
      return MediaRenderer.fromDevices([device], SoapClient(client), client)!;
    }

    setUp(() {
      droppedRequests.clear();
      list = FakeList();
      context = '';
      incomplete = missing = mismatch = legacy = offline = losePlayReply = slowUpload = false;
      mode = 4;
      original = [];
      advanceAfterTransport = null;
      tracksById.clear();
      client = MockClient((req) async {
        if (offline) throw TimeoutException('WiiM did not answer');
        if (req.method == 'GET') {
          expect(req.url, svc(service).scpdUrl);
          expect(req.headers['connection'], 'close');
          if (missing) return http.Response('', 404);
          final names = incomplete ? actions.skip(1) : actions.where((a) => !legacy || a != 'GetQueueLoopMode');
          final xml = names.map((name) => '<action><name>$name</name></action>').join();
          return http.Response('<scpd><actionList>$xml</actionList></scpd>', 200);
        }
        final (:type, :action, :arg) = list.request(req);
        if (droppedRequests.remove(action)) throw http.ClientException('Connection closed before full header', req.url);
        if (actions.contains(action)) expect(type, service);
        var out = '';
        switch (action) {
          case 'CreateQueue':
          case 'AppendTracksInQueueEx':
            final xml = arg('QueueContext');
            final tracks = XmlDocument.parse(xml).findAllElements('Tracks').single;
            if (action == 'CreateQueue') {
              context = xml;
              list.ids.clear();
              if (slowUpload) await settle();
            } else {
              expect([arg('Direction'), arg('StartIndex'), arg('Play')], ['0', '${list.ids.length}', '0']);
            }
            for (final track in tracks.childElements) {
              final id = list.insert(list.ids.lastOrNull ?? 0, track.getElement('URL')!.innerText,
                  track.getElement('Metadata')!.innerText);
              tracksById[id] = track;
            }
            if (mode == 2 || mode == 3) {
              original = List.of(list.ids);
              list.ids.setAll(0, original.reversed);
            }
          case 'MoveTracksInQueue':
            final moved = list.ids.removeAt(int.parse(arg('IndexList')) - 1);
            list.ids.insert(int.parse(arg('ToIndex')) - 1, moved);
          case 'RemoveTracksInQueue':
            expect(arg('RangStart'), arg('RangEnd'));
            list.remove(list.ids[int.parse(arg('RangStart')) - 1]);
          case 'BrowseQueue':
            expect(arg('QueueName'), 'CurrentQueue');
            if (context.isEmpty) {
              return http.Response('<Envelope><Body><UPnPError><errorCode>501</errorCode></UPnPError></Body></Envelope>', 500);
            }
            final doc = XmlDocument.parse(context);
            final saved = doc.findAllElements('Tracks').single;
            saved.children.clear();
            for (final (i, id) in list.ids.indexed) {
              final copy = XmlElement(XmlName.parts('Track${i + 1}'));
              copy.children.addAll(tracksById[id]!.children.map((e) => e.copy()));
              saved.children.add(copy);
            }
            final xml = doc.toXmlString();
            final reply = mismatch ? xml.replaceFirst('track1.flac', 'other.flac') : xml;
            out = '<QueueContext>${XmlText(reply).toXmlString()}</QueueContext>';
          case 'PlayQueueWithIndex':
            expect(arg('QueueName'), 'CurrentQueue');
            list.current = list.ids[int.parse(arg('Index')) - 1];
            list.state = 'Playing';
            if (losePlayReply) throw http.ClientException('Lost playback acknowledgement', req.url);
          case 'GetQueueIndex':
            expect(arg('QueueName'), 'CurrentQueue');
            out = '<CurrentIndex>${list.ids.indexOf(list.current) + 1}</CurrentIndex><TrackNums>${list.ids.length}</TrackNums>';
          case 'SetQueueLoopMode':
            final next = int.parse(arg('LoopMode'));
            final shuffled = mode == 2 || mode == 3;
            if ((next == 2 || next == 3) != shuffled) {
              if (!shuffled) original = List.of(list.ids);
              list.ids
                ..clear()
                ..addAll(shuffled ? original : [list.current, ...original.reversed.where((id) => id != list.current)]);
            }
            mode = next;
            list.repeat = mode == 0 || mode == 2;
          case 'GetQueueLoopMode':
            out = '<LoopMode>$mode</LoopMode>';
          case 'Stop':
            list.state = 'Stopped';
          case 'GetTransportInfo':
            out = list.transportInfo;
            if (advanceAfterTransport != null) {
              list.finishTrack();
              list.state = advanceAfterTransport!;
              advanceAfterTransport = null;
            }
          case 'GetPositionInfo':
            out = list.positionInfo;
          default:
            fail('Unexpected WiiM action $action');
        }
        return envelope(action, type, out);
      });
      renderer = wiimAt('renderer');
    });

    Future<RendererQueue> connect({Duration pollInterval = const Duration(seconds: 1),
        bool followExternal = true}) async {
      final queue = await renderer.createQueue(pollInterval: pollInterval, followExternalWiiM: followExternal);
      addTearDown(queue.dispose);
      return queue;
    }

    for (final failure in ['missing', 'incomplete']) {
      test('a $failure PlayQueue description falls back before any control request', () async {
        missing = failure == 'missing';
        incomplete = !missing;
        final queue = await connect();
        expect(renderer.strategy, QueueStrategy.avTransport);
        expect(queue.heldByRenderer, isFalse);
        expect(list.calls, isEmpty);
      });
    }

    test('a failed capability request can be retried without falling back to AVTransport', () async {
      offline = true;
      await expectLater(connect(), throwsA(isA<TimeoutException>()));
      expect(renderer.strategy, QueueStrategy.wiim);
      offline = false;
      expect((await connect()).heldByRenderer, isTrue);
      expect(list.calls, isEmpty);
    });

    test('an interrupted WiiM attach retries only the failed read, once', () async {
      const read = 'GetQueueLoopMode';
      final saved = [entry(1), entry(2)];
      final q = await connect();
      await q.playQueue(saved, startIndex: 1);
      final again = await connect();
      for (final failures in [1, 2]) {
        list.calls.clear();
        droppedRequests.addAll(List.filled(failures, read));
        if (failures == 1) {
          expect(await again.attach(saved), isTrue);
          expect(again.index, 1);
        } else {
          await expectLater(again.attach(saved), throwsA(isA<http.ClientException>()));
        }
        expect(list.calls, ['BrowseQueue', 'GetTransportInfo', 'GetPositionInfo', 'GetQueueIndex', read, read]);
      }

      list.calls.clear();
      droppedRequests.add('PlayQueueWithIndex');
      await expectLater(q.skipTo(0), throwsA(isA<http.ClientException>()));
      expect(list.calls, ['PlayQueueWithIndex']);
    });

    test('only a fully uploaded queue and the requested playing occurrence confirm a lost Play', () async {
      final album = List.generate(40, (i) => entry(i % 3 + 1));
      final q = await connect() as RendererHeldQueue;
      WiiMHandoff? handoff;
      Future<void> start() => q.playQueue(album, startIndex: 34, onPlayRequested: (value) => handoff = value);
      for (final action in ['CreateQueue', 'SetQueueLoopMode', 'AppendTracksInQueueEx']) {
        droppedRequests.add(action);
        await expectLater(start(), throwsA(isA<http.ClientException>()));
        expect(handoff, isNull, reason: action);
      }
      await expectLater(q.playQueue(album, onPlayRequested: (_) => throw StateError('Phone playback changed')), throwsStateError);
      expect(list.calls, isNot(contains('PlayQueueWithIndex')), reason: 'cancelled after upload and before Play');

      losePlayReply = true;
      await expectLater(start(), throwsA(isA<http.ClientException>()));
      expect(list.calls.where((name) => name == 'PlayQueueWithIndex'), hasLength(1));
      final target = list.current;
      // Another controller enables native shuffle while the phone reconnects.
      mode = 3;
      list.ids.setAll(0, list.ids.reversed.toList());
      final again = await connect() as RendererHeldQueue;
      list.calls.clear();
      Future<bool> confirm() => again.attach([], handoff: handoff!);
      list.current = 0;
      list.uris[0] = list.uris[target]!;
      expect(await confirm(), isFalse, reason: 'matching URI without an indexed occurrence');
      list.current = list.ids.firstWhere((id) => id != target && list.uris[id] == list.uris[target]);
      expect(await confirm(), isFalse, reason: 'same URI, different occurrence');
      list.current = target;
      list.state = 'TRANSITIONING';
      expect(await confirm(), isFalse);
      list.state = 'Playing';
      list.uris[target] = 'https://radio.example/live';
      expect(await confirm(), isFalse, reason: 'external input');
      list.uris[target] = album[34].resource.uri.toString();
      mismatch = true;
      expect(await confirm(), isFalse, reason: 'another queue entry changed');
      mismatch = false;
      final metadata = tracksById[target]!.getElement('Metadata')!;
      final originalMetadata = metadata.innerText;
      metadata.innerText = originalMetadata.replaceFirst('id="2"', 'id="other"');
      expect(await confirm(), isFalse, reason: 'replacement DIDL item at the same occurrence and URI');
      metadata.innerText = originalMetadata;
      expect(await confirm(), isTrue);
      expect(again.queue, album.reversed);
      expect(again.queue[again.index], same(album[34]));
      expect(list.calls, everyElement(isIn(reads)));
    });

    test('loads the entire album with DIDL and starts at the requested duplicate', () async {
      final queue = await connect();
      expect(renderer.strategy, QueueStrategy.wiim);
      expect(queue.heldByRenderer, isTrue);
      final special = queueEntryFromMetadata(Uri.parse('http://server/track2.flac?a=1&b=2'), wrapDidlLite(
          '<item id="2"><dc:title>Two &amp; more</dc:title><upnp:artist>Artist</upnp:artist>'
          '<upnp:album>Album</upnp:album><upnp:albumArtURI>http://server/cover.jpg</upnp:albumArtURI>'
          '<res protocolInfo="http-get:*:audio/flac:*">http://server/track2.flac?a=1&amp;b=2</res></item>'));
      final album = [entry(1), special, entry(1), entry(3)];
      await queue.playQueue(album, startIndex: 2);
      expect(list.calls, containsAllInOrder(['CreateQueue', 'BrowseQueue', 'PlayQueueWithIndex']));
      final root = XmlDocument.parse(context).rootElement;
      expect(root.name.local, 'PlayList');
      expect(root.getElement('ListName')!.innerText, 'CurrentQueue');
      final info = root.getElement('ListInfo')!;
      expect(info.getElement('QueueVersion')!.innerText, '2.0');
      expect(info.getElement('TotalNumber')!.innerText, '4');
      expect(info.getElement('TrackNumber')!.innerText, '4');
      expect(info.getElement('LastPlayIndex')!.innerText, '3');
      final tracks = root.getElement('Tracks')!.childElements;
      expect(tracks.map((t) => t.name.local), ['Track1', 'Track2', 'Track3', 'Track4']);
      expect(tracks.map((t) => t.getElement('Id')!.innerText), ['1', '2', '3', '4']);
      expect(list.ids.map((id) => list.uris[id]), album.map((e) => e.resource.uri.toString()));
      expect(list.ids.map((id) => list.metadata[id]), album.map((e) => e.didl));
      expect(list.current, list.ids[2]);
      expect(queue.index, 2);
      await queue.skipTo(0);
      expect(list.current, list.ids.first);
      expect(list.calls.where((name) => name == 'CreateQueue'), hasLength(1));
    });

    test('large queues are sent in bounded requests and verified before starting', () async {
      final queue = await connect();
      final album = List.generate(60, (i) => entry(i + 1));
      await queue.playQueue(album, startIndex: 47);
      expect(list.calls.where((name) => name == 'CreateQueue'), hasLength(1));
      expect(list.calls, contains('AppendTracksInQueueEx'));
      expect(list.ids.map((id) => list.uris[id]), album.map((e) => e.resource.uri.toString()));
      expect(list.current, list.ids[47]);
    });

    test('native shuffle follows the playing duplicate across batches and repeat modes', () async {
      final q = await connect() as RendererHeldQueue;
      final album = List.generate(40, (i) => entry(i % 3 + 1));
      final orders = <List<QueueEntry>>[];
      q.onOrderChanged = (order, index) {
        expect(order[index], same(album[34]));
        orders.add(order);
      };
      await q.playQueue(album, startIndex: 34, shuffle: true);
      final mixed = [album[34], ...album.reversed.where((e) => e != album[34])];
      expect(q.queue, mixed);
      expect(q.index, 0);
      expect(mode, 3);
      await q.setRepeat(QueueRepeat.all);
      expect(mode, 2);
      expect(q.queue, mixed);
      await q.setRepeat(QueueRepeat.one);
      expect(mode, 1);
      expect(q.queue, album);
      expect(q.index, 34);
      await q.setRepeat(QueueRepeat.off);
      expect(mode, 3);
      await q.setShuffle(false);
      expect(mode, 4);
      expect(q.queue, album);
      expect(q.index, 34);
      expect(orders, [mixed, album, mixed, album]);
      expect(list.calls.where((a) => a == 'CreateQueue'), hasLength(1));
      expect(list.calls.where((a) => a == 'PlayQueueWithIndex'), hasLength(1));
      expect(list.calls, isNot(contains('RemoveTracksInQueue')));
    });

    test('a new album cancels inherited shuffle before appending and choosing the start', () async {
      final q = await connect() as RendererHeldQueue;
      await q.playQueue([entry(1), entry(2)], shuffle: true);
      final next = await connect() as RendererHeldQueue;
      final album = List.generate(40, (i) => entry(i + 1));
      await next.playQueue(album, startIndex: 35, shuffle: true);
      expect(next.queue.first, same(album[35]));
      expect(next.index, 0);
      expect(mode, 3);
      await next.setShuffle(false);
      expect(next.queue, album);
      expect(next.index, 35);
    });

    test('reconnect reads the mode without writing and skips in device order', () async {
      final q = await connect() as RendererHeldQueue;
      final album = [entry(1), entry(2), entry(1), entry(3)];
      await q.playQueue(album, startIndex: 2);
      await q.setShuffle(true);
      final again = await connect() as RendererHeldQueue;
      list.calls.clear();
      expect(await again.attach(q.queue), isTrue);
      expect(list.calls, isNot(contains('SetQueueLoopMode')));
      await again.skipTo(1);
      expect(mode, 3);
      await again.setShuffle(false);
      expect(again.queue, album);
      expect(again.index, 3);
    });

    test('repeat one remembers shuffle through a read-only restart', () async {
      final album = [entry(1), entry(2), entry(3)];
      final q = await connect() as RendererHeldQueue;
      await q.setRepeat(QueueRepeat.one);
      await q.playQueue(album, startIndex: 1, shuffle: true);
      expect(mode, 1);
      final again = await connect() as RendererHeldQueue;
      await again.setRepeat(QueueRepeat.one);
      list.calls.clear();
      expect(await again.attach(album, shuffle: true), isTrue);
      expect(list.calls, isNot(contains('SetQueueLoopMode')));
      await again.setRepeat(QueueRepeat.off);
      expect(mode, 3);
      expect(again.queue.first, same(album[1]));
      expect(again.index, 0);
    });

    test('an unrelated readback is never adopted as a shuffle', () async {
      final q = await connect() as RendererHeldQueue;
      final album = [entry(1), entry(2), entry(3)];
      await q.playQueue(album, startIndex: 1);
      mismatch = true;
      await expectLater(q.setShuffle(true), throwsFormatException);
      expect(q.queue, album);
      expect(q.index, 1);
    });

    test('without loop readback the queue still supports app-side shuffle', () async {
      legacy = true;
      final q = await connect() as RendererHeldQueue;
      expect(q.supportsShuffle, isFalse);
      await q.playQueue([entry(1), entry(2)]);
      expect(mode, 4);
      expect(list.calls, isNot(contains('GetQueueLoopMode')));
    });

    test('inserting before the album and removing a duplicate keep the playing occurrence', () async {
      final session = await connect() as RendererHeldQueue;
      // A native batch queue must stay complete beyond the streaming limit.
      final queue = RendererHeldQueue(session.backend, maxLoaded: 3);
      addTearDown(queue.dispose);
      await queue.playQueue([entry(1), entry(2), entry(1)], startIndex: 2);
      final playing = list.current;
      await queue.insert(0, [entry(9)]);
      await queue.removeAt(1);
      await queue.insert(queue.queue.length, [entry(7)]);
      expect(list.order, ['track9.flac', 'track2.flac', 'track1.flac', 'track7.flac']);
      expect(list.ids[queue.index], playing);
      expect(list.current, playing);
      expect(list.calls.where((name) => name == 'PlayQueueWithIndex'), hasLength(1));
    });

    test('a changed readback never starts the wrong list or falls back to one track', () async {
      final queue = await connect();
      mismatch = true;
      await expectLater(queue.playQueue([entry(1), entry(2)]), throwsFormatException);
      expect(list.calls, isNot(contains('PlayQueueWithIndex')));
      expect(list.calls, isNot(contains('SetAVTransportURI')));
    });

    test('attach follows a named WiiM album and its playing duplicate with or without a matching snapshot', () async {
      final saved = [entry(1), entry(2), entry(1)];
      final queue = await connect();
      expect(await queue.attach(saved), isFalse, reason: 'no current queue on the device');
      await queue.playQueue(saved);
      context = context.replaceFirst('<ListName>CurrentQueue</ListName>', '<ListName>The Sound of the Eighth Season</ListName>')
          .replaceFirst('<SourceName>Local</SourceName>', '<SourceName>UPnPServer</SourceName>');
      for (final (i, id) in list.ids.indexed) {
        tracksById[id]!.getElement('Id')!.innerText = '${27535 + i}';
        tracksById[id]!.getElement('Source')!.innerText = 'UPnPServer';
      }
      list.current = list.ids.last;
      list.calls.clear();
      final again = await connect() as RendererHeldQueue;
      await again.setRepeat(QueueRepeat.all);
      for (final local in [<QueueEntry>[], [entry(9)], [...saved, entry(4)]]) {
        expect(await again.attach(local), isTrue);
        expect(again.importedQueue, isTrue);
        expect(again.queue.map((e) => e.item.title), ['Track 1', 'Track 2', 'Track 1']);
        expect(again.current.index, 2);
        expect(again.current.state, TransportState.playing);
        expect(again.current.position, const Duration(seconds: 10));
      }
      list.uris[list.current] = 'http://another/input';
      expect(await again.attach(saved), isFalse);
      list.uris[list.current] = saved.last.resource.uri.toString();
      expect(await again.attach(saved), isTrue);
      expect(again.importedQueue, isFalse);
      expect(again.index, 2);
      expect(again.queue, saved);
      expect(list.calls, everyElement(isIn(reads)));
      await again.setRepeat(QueueRepeat.all);
      expect(list.calls.last, 'SetQueueLoopMode');
      expect(list.repeat, isTrue);
    });

    test('a provider-owned queue or track cannot be adopted even with matching playback and URI', () async {
      final saved = [entry(1), entry(2)];
      final q = await connect() as RendererHeldQueue;
      late WiiMHandoff handoff;
      await q.playQueue(saved, onPlayRequested: (value) => handoff = value);
      final named = context.replaceFirst('<ListName>CurrentQueue</ListName>', '<ListName>Album</ListName>');
      final source = tracksById[list.current]!.getElement('Source')!;
      final again = await connect() as RendererHeldQueue;
      for (final (queueSource, trackSource, available) in [
        ('TIDAL', 'OnlineMusic', false),
        ('Local', 'Tidal', false),
        ('DLNA', 'UPnP', true),
        ('', '', true),
      ]) {
        context = named.replaceFirst('<SourceName>Local</SourceName>', '<SourceName>$queueSource</SourceName>');
        source.innerText = trackSource;
        list.calls.clear();
        expect(await again.attach(saved), available);
        expect(await again.attach(saved, handoff: handoff), available);
        expect(list.calls, available ? everyElement(isIn(reads)) : ['BrowseQueue', 'BrowseQueue']);
      }
    });

    test('Minstrel only reattaches to its own WiiM list and keeps the original metadata', () async {
      final saved = [entry(1), entry(2), entry(1)];
      final q = await connect(followExternal: false);
      await q.playQueue(saved, startIndex: 2);
      final current = tracksById[list.current]!;
      current.getElement('Metadata')!.innerText = wrapDidlLite(
          '<item id=""><dc:title>Other title</dc:title><res protocolInfo="http-get:*:audio/mpeg:*"/></item>');
      final own = context;
      list.calls.clear();
      final again = await connect(followExternal: false);
      expect(await again.attach([]), isFalse);
      expect(list.calls, isEmpty);
      expect(await again.attach(saved.sublist(1)), isFalse);
      expect(await again.attach([entry(3), entry(2), entry(1)]), isFalse);
      for (final (name, source, track) in [
        ('CurrentQueue', 'Tidal', 'Tidal'),
        ('Album', 'UPnPServer', 'UPnPServer'),
        ('Album', 'Local', 'OnlineMusic'),
        ('Album', 'Local', 'Local'),
        ('CurrentQueue', 'OnlineMusic', 'Local'),
        ('CurrentQueue', 'Local', 'UPnPServer'),
      ]) {
        context = own.replaceFirst('CurrentQueue', name).replaceFirst('Local', source);
        current.getElement('Source')!.innerText = track;
        expect(await again.attach(saved), isFalse);
        expect(again.queue, isEmpty);
      }
      context = own;
      current.getElement('Source')!.innerText = 'OnlineMusic';
      expect(await again.attach(saved), isTrue);
      expect(again.queue, saved);
      expect(again.index, 2);
      expect(again.current.position, const Duration(seconds: 10));
      expect(list.calls, everyElement(isIn(reads)));
    });

    test('an Ultra returning Local tracks keeps Minstrel in control after reconnect, resume and shuffle', () async {
      final saved = List.generate(23, (i) => entry(i + 1));
      final first = await connect(followExternal: false);
      await first.playQueue(saved);
      for (final track in tracksById.values) {
        track.getElement('Source')!.innerText = 'Local';
      }
      list.calls.clear();
      final q = await connect(followExternal: false, pollInterval: const Duration(milliseconds: 10)) as RendererHeldQueue;
      expect(await q.attach(saved.reversed.toList()), isFalse);
      expect(await q.attach(saved), isTrue);
      expect(q.queue, saved);
      expect(q.current.state, TransportState.playing);
      expect(q.current.position, const Duration(seconds: 10));
      expect(list.calls, everyElement(isIn(reads)));

      Future<void> pauseAndResume() async {
        list.calls.clear();
        list.state = 'Paused';
        await q.status.firstWhere((s) => s.state == TransportState.paused).timeout(const Duration(seconds: 2));
        list.state = 'Playing';
        final resumed = await q.status.firstWhere((s) => s.detached || s.state == TransportState.playing)
            .timeout(const Duration(seconds: 2));
        expect(resumed.detached, isFalse);
        expect(resumed.index, list.ids.indexOf(list.current));
        expect(list.calls, everyElement(isIn(reads)));
        expect(list.calls.where((name) => name == 'BrowseQueue'), hasLength(1));
      }

      await pauseAndResume();
      await q.setShuffle(true);
      expect(q.queue.first, same(saved.first));
      await pauseAndResume();
      await q.setShuffle(false);
      expect(q.queue, saved);
      await q.move(3, 1);
      await pauseAndResume();
      for (final (i, track) in [saved[3], saved[1], saved[2]].indexed) {
        list.finishTrack();
        final next = await q.status.firstWhere((s) => s.detached || s.index == i + 1).timeout(const Duration(seconds: 2));
        expect(next.detached, isFalse);
        expect(next.state, TransportState.playing);
        expect(q.queue[next.index], same(track));
      }
    });

    Future<RendererQueue> playOwnedQueue(List<QueueEntry> entries, {int startIndex = 0}) async {
      final q = await connect(followExternal: false, pollInterval: const Duration(milliseconds: 10));
      await q.playQueue(entries, startIndex: startIndex);
      await q.status.firstWhere((s) => s.state == TransportState.playing);
      return q;
    }

    Future<void> advanceBetweenReads(RendererQueue q, String initial, String settled) async {
      list.calls.clear();
      list.state = initial;
      advanceAfterTransport = settled;
      final next = await q.status.first.timeout(const Duration(seconds: 2));
      expect(next.index, 1);
      expect(next.state, transportStates[settled]);
      expect(next.detached, isFalse);
      expect(list.calls.where((name) => name == 'GetTransportInfo'), hasLength(2));
      expect(list.calls.where((name) => name == 'BrowseQueue'), hasLength(settled == 'PLAYING' ? 1 : 0));
    }

    for (final (initial, settled) in [
      ('STOPPED', 'PLAYING'),
      ('PAUSED_PLAYBACK', 'PLAYING'),
      ('STOPPED', 'PAUSED_PLAYBACK'),
      ('STOPPED', 'STOPPED'),
    ]) {
      test('a WiiM advance between reads confirms $settled after $initial before publishing the next track', () async {
        final q = await playOwnedQueue([entry(1), entry(1)]);
        await advanceBetweenReads(q, initial, settled);
        expect(list.calls, everyElement(isIn(reads)));
      });
    }

    test('a confirmed stop after advancing to the last track still repeats if WiiM refused repeat all', () async {
      final q = await playOwnedQueue([entry(1), entry(2)]);
      droppedRequests.add('SetQueueLoopMode');
      await q.setRepeat(QueueRepeat.all);
      expect(droppedRequests, isEmpty);
      expect(list.repeat, isFalse);
      await advanceBetweenReads(q, 'STOPPED', 'STOPPED');
      final restart = await q.status.firstWhere((s) => s.state == TransportState.playing).timeout(const Duration(seconds: 2));
      expect(restart.index, 0);
      expect(list.calls.where((name) => name == 'PlayQueueWithIndex'), hasLength(1));
    });

    test('an explicit stop during a WiiM advance is reported on the first poll', () async {
      final q = await playOwnedQueue([entry(1), entry(2)]);
      list.finishTrack();
      await q.stop();
      list.calls.clear();
      final stopped = await q.status.first.timeout(const Duration(seconds: 2));
      expect(stopped.index, 1);
      expect(stopped.state, TransportState.stopped);
      expect(list.calls.where((name) => name == 'GetTransportInfo'), hasLength(1));
    });

    test('an upload and a slow transition cannot displace the current Minstrel queue', () async {
      final q = await playOwnedQueue([entry(1)]);
      final seen = <RendererStatus>[];
      final sub = q.status.listen(seen.add);
      addTearDown(sub.cancel);
      slowUpload = true;
      final album = [entry(2), entry(3)];
      await q.playQueue(album);
      final uri = list.uris[list.current]!;
      list.state = 'TRANSITIONING';
      list.uris[list.current] = '';
      final retry = await connect(followExternal: false);
      await expectLater(retry.attach(album), throwsFormatException);
      await settle();
      expect(seen.where((s) => s.detached), isEmpty);
      list.uris[list.current] = uri;
      list.state = 'Playing';
      final active = await q.status.firstWhere((s) => s.state == TransportState.playing).timeout(const Duration(seconds: 2));
      expect(active.position, const Duration(seconds: 10));
      expect(q.queue, album);
    });

    test('TIDAL Connect takes precedence over a stale playing queue and cannot supply its volume', () async {
      renderer = wiimAt(wiimHost);
      var reply = '{"mode":"10","status":"play","vol":"23"}';
      await withWiimServer((request) {
        expect(request.uri.queryParameters['command'], 'getPlayerStatus');
        request.response.write(reply);
      }, () async {
        final album = [entry(1), entry(2)];
        final q = await playOwnedQueue(album);
        expect(q.current.playingVolume, 23);
        list.calls.clear();
        reply = '{"mode":32,"status":"play","vol":15}';
        final last = await q.status.firstWhere((s) => s.detached).timeout(const Duration(seconds: 2));
        expect(last.playingVolume, isNull);
        expect(list.state, 'Playing');
        expect(await (await connect(followExternal: false)).attach(album), isFalse);
        expect(list.calls, everyElement(isIn(reads)));
      });
    });

    test('a physical input overrides a still playing CurrentQueue only for our own session', () async {
      renderer = wiimAt(wiimHost);
      var reply = '{"mode":"10"}';
      final commands = <String>[];
      await withWiimServer((request) {
        final command = request.uri.queryParameters['command']!;
        commands.add(command);
        if (command == 'setPlayerCmd:switchmode:wifi') {
          expect(list.calls, isEmpty);
          reply = '{"mode":"10"}';
          request.response.write('OK');
        } else {
          expect(command, 'getPlayerStatus');
          request.response.write(reply);
        }
      }, () async {
        final album = [entry(1), entry(2)];
        final q = await playOwnedQueue(album, startIndex: 1);
        await q.setRepeat(QueueRepeat.one);
        for (final unknown in ['malformed', '{"mode":0}', '{"mode":32}', '{"mode":999}', '{"mode":49,"error":"failed"}']) {
          reply = unknown;
          expect((await q.status.first).detached, isFalse);
        }
        list.calls.clear();
        reply = '{"mode":"49"}';
        final last = await q.status.firstWhere((s) => s.detached).timeout(const Duration(seconds: 2));
        expect(last.index, 1);
        expect(last.position, const Duration(seconds: 10));
        expect(last.connectionLost, isFalse);
        expect(list.state, 'Playing');
        reply = '{"mode":43}';
        expect(await (await connect(followExternal: false)).attach(album), isFalse);
        final before = commands.length;
        expect(await (await connect()).attach(album), isTrue);
        expect(commands, hasLength(before));
        expect(commands, everyElement('getPlayerStatus'));
        expect(list.calls, everyElement(isIn(reads)));

        list.calls.clear();
        commands.clear();
        await q.playQueue(album, startIndex: 1);
        final playing = await q.status.firstWhere((s) => s.state == TransportState.playing).timeout(const Duration(seconds: 2));
        expect(playing.index, 1);
        expect(commands.take(2), ['getPlayerStatus', 'setPlayerCmd:switchmode:wifi']);
        expect(commands.skip(2), everyElement('getPlayerStatus'));
        expect(list.calls.where((name) => name == 'PlayQueueWithIndex'), hasLength(1));
      });
    });

    for (final change in ['different URL', 'missing URL', 'same album in WiiM Home']) {
      test('WiiM takeover with $change keeps the last time and does not restart repeat', () async {
        final album = [entry(1), entry(2)];
        final q = await playOwnedQueue(album, startIndex: 1);
        await q.setRepeat(QueueRepeat.one);
        final seen = <RendererStatus>[];
        final sub = q.status.listen(seen.add);
        addTearDown(sub.cancel);
        if (change == 'same album in WiiM Home') {
          list.state = 'Paused';
          await q.status.firstWhere((s) => s.state == TransportState.paused);
          context = context.replaceFirst('CurrentQueue', 'Album');
          list.state = 'Playing';
        } else {
          list.uris[list.current] = change == 'missing URL' ? '' : 'https://other.example/live';
          list.state = 'Stopped';
        }
        seen.clear();
        list.calls.clear();
        final last = await q.status.firstWhere((s) => s.detached).timeout(const Duration(seconds: 2));
        expect(last.index, 1);
        expect(last.position, const Duration(seconds: 10));
        expect(seen, hasLength(1));
        expect(list.calls.where((name) => name == 'GetTransportInfo'), hasLength(3));
        expect(list.calls.where((name) => name == 'BrowseQueue'), hasLength(change == 'same album in WiiM Home' ? 1 : 0));
        expect(list.calls, everyElement(isIn(reads)));
        await q.playQueue(album);
        final resumed = await q.status.firstWhere((s) => s.state == TransportState.playing);
        expect(resumed.detached, isFalse);
        expect(resumed.index, 0);
      });
    }

    test('WiiM reconnect keeps server artwork per occurrence through a saved queue', () async {
      final first = entry(1);
      final second = queueEntryFromMetadata(first.resource.uri, wrapDidlLite(
          '<item id="2" refID="1"><dc:title>Second</dc:title>'
          '<upnp:albumArtURI dlna:profileID="JPEG_TN">http://server/small.jpg</upnp:albumArtURI>'
          '<upnp:albumArtURI>http://server/large.jpg</upnp:albumArtURI></item>'));
      final saved = [first, second];
      final q = await connect();
      await q.playQueue(saved, startIndex: 1);
      const cached = 'https://renderer/data/lmp_cover_600x600_example.jpeg';
      for (final track in tracksById.values) {
        track.getElement('Metadata')!.innerText = wrapDidlLite(
            '<item id=""><dc:title>Live title</dc:title><upnp:albumArtURI>$cached</upnp:albumArtURI></item>');
      }
      final again = await connect();
      list.calls.clear();
      expect(await again.attach(saved), isTrue);
      expect(list.calls, everyElement(isIn(reads)));
      expect(again.index, 1);
      expect(again.queue.first.item.albumArt.toString(), cached, reason: 'no saved cover');
      final current = again.queue[again.index].item;
      expect(current.title, 'Live title');
      expect(current.albumArt, second.item.albumArt);
      expect(current.additionalAlbumArt, second.item.additionalAlbumArt);
      expect(current.rawXml, contains('dlna:profileID="JPEG_TN"'));
      expect(current.rawXml, isNot(contains(cached)));
      final snapshot = QueueSnapshot(
          outputId: 'uuid:wiim', entries: again.queue, index: again.index, position: Duration.zero);
      final restored = QueueSnapshot.decode(snapshot.encode())!;
      expect(restored.entries[restored.index].item.albumArt.toString(), 'http://server/small.jpg');

      final live = tracksById[list.current]!.getElement('Metadata')!;
      live.innerText = wrapDidlLite('<item id="2" refID="other"><upnp:albumArtURI>$cached</upnp:albumArtURI></item>');
      expect(await again.attach(saved), isTrue);
      expect(again.queue.last.item.albumArt.toString(), cached);
      live.innerText = wrapDidlLite('<item id="other"><dc:title>Replacement</dc:title></item>');
      expect(await again.attach(saved), isTrue);
      expect(again.queue.last.item.albumArt, isNull);
    });

    test('the WiiM can change one duplicate title while keeping the same list of URLs', () async {
      final first = entry(1);
      final reference = queueEntryFromMetadata(first.resource.uri, wrapDidlLite(
          first.item.rawXml.replaceFirst('parentID=', 'refID="original" parentID=')), serverUdn: 'uuid:library');
      final saved = [first, reference];
      final q = await connect();
      await q.playQueue(saved, startIndex: 1);
      tracksById[list.ids.first]!.getElement('Metadata')!.innerText = '';
      final metadata = tracksById[list.current]!.getElement('Metadata')!;
      metadata.innerText = wrapDidlLite('<item><dc:title>Live version</dc:title><upnp:album>Concert</upnp:album></item>');
      final again = await connect();
      expect(await again.attach(saved), isTrue);
      expect(again.index, 1);
      expect(again.queue.first, same(first));
      final current = again.queue[again.index].item;
      expect(current.title, 'Live version');
      expect(current.album, 'Concert');
      expect(current.composer, 'Composer 1');
      expect(current.id, '1');
      expect(XmlDocument.parse(current.rawXml).rootElement.getAttribute('refID'), 'original');
      expect(current.serverUdn, 'uuid:library');
    });

    test('selecting or reconnecting to a WiiM reads its queue without switching inputs', () async {
      final q = await connect() as RendererHeldQueue;
      expect(await q.attach([], includeStopped: true), isFalse);
      list.state = 'Playing'; // Another input, with no CurrentQueue at all.
      expect(await q.attach([]), isFalse);
      context = '<PlayList><ListName>CurrentQueue</ListName><Tracks/></PlayList>';
      expect(await q.attach([], includeStopped: true), isFalse);
      expect(list.calls, everyElement(isIn(reads)));

      late WiiMHandoff handoff;
      await q.playQueue([entry(1), entry(2)], startIndex: 1, onPlayRequested: (value) => handoff = value);
      final again = await connect() as RendererHeldQueue;
      list.calls.clear();
      expect(transportStates.values.toSet(), TransportState.values.toSet());
      for (final state in transportStates.entries) {
        list.state = state.key;
        expect(await renderer.transport!.transportState(), state.value, reason: state.key);
        final available = state.value != TransportState.unknown && state.value != TransportState.noMediaPresent;
        expect(await again.attach([], includeStopped: true), available, reason: state.key);
        if (available) expect(again.current.state, state.value);
        expect(await again.attach([], handoff: handoff), state.value == TransportState.playing, reason: state.key);
      }
      list.state = 'Stopped';
      list.uris[list.current] = '';
      expect(await again.attach([], handoff: handoff), isFalse);
      expect(await again.attach([], includeStopped: false), isFalse);
      expect(await again.attach([], includeStopped: true), isTrue);
      expect(await again.attach([]), isTrue);
      expect(again.index, 1);
      expect(again.current.state, TransportState.stopped);
      // CurrentQueue is still populated while AVTransport reports another source.
      for (final (source, state, uri) in [
        ('HDMI', 'Playing', ''),
        ('Wi-Fi radio', 'Playing', 'https://radio.example/live'),
        ('Optical', 'Paused', ''),
        ('Changing inputs', 'TRANSITIONING', ''),
        ('Unknown input', 'UNKNOWN', 'http://other/source'),
      ]) {
        list.state = state;
        list.uris[list.current] = uri;
        for (final includeStopped in [null, false, true]) {
          expect(await again.attach([], includeStopped: includeStopped), isFalse, reason: source);
        }
      }
      expect(list.calls, everyElement(isIn(reads)));
    });

    test('an alternate audio resource in the indexed track identifies the current DIDL occurrence', () async {
      final q = await connect();
      await q.playQueue([entry(1), entry(2)], startIndex: 1);
      final metadata = tracksById[list.current]!.getElement('Metadata')!;
      metadata.innerText = metadata.innerText
          .replaceFirst('parentID=', 'refID="original-2" parentID=')
          .replaceFirst('</item>', '<res protocolInfo="http-get:*:audio/mpeg:*">http://server/alias.mp3</res></item>');
      list.uris[list.current] = 'http://server/alias.mp3';
      list.state = 'Paused';
      final again = await connect() as RendererHeldQueue;
      expect(await again.attach([], includeStopped: false), isTrue);
      expect(again.current.state, TransportState.paused);
      expect(again.queue[again.index].item.title, 'Track 2');
      expect(again.queue[again.index].item.refId, 'original-2');
    });

    test('polling confirms the playing occurrence, loses confirmation offline, and follows the next duplicate', () async {
      final q = await connect(pollInterval: const Duration(milliseconds: 10)) as RendererHeldQueue;
      final album = [entry(1), entry(1)];
      await q.playQueue(album);
      expect(q.isPlaying(album.first), isFalse, reason: 'PlayQueueWithIndex was only acknowledged');
      list.calls.clear();
      for (final uri in ['https://radio.example/live', '']) {
        list.uris[list.current] = uri;
        final external = await q.status.first;
        expect(external.state, TransportState.playing);
        expect(external.index, 0);
        expect(external.detached, isFalse);
        expect(q.isPlaying(album.first), isFalse, reason: 'the retained index alone cannot identify the input');
      }

      list.uris[list.current] = album.first.resource.uri.toString();
      await q.status.first;
      expect(q.isPlaying(album.first), isTrue);
      expect(q.isPlaying(album.last), isFalse);
      final lost = q.status.firstWhere((s) => s.connectionLost);
      offline = true;
      expect((await lost).detached, isFalse);
      expect(q.isPlaying(album.first), isFalse);
      final recovered = q.status.firstWhere((s) => !s.connectionLost);
      list.finishTrack();
      offline = false;
      expect((await recovered).index, 1);
      expect(q.isPlaying(album.last), isTrue);
      expect(q.isPlaying(album.first), isFalse);
      expect(list.calls, everyElement(isIn(['GetQueueIndex', 'GetTransportInfo', 'GetPositionInfo'])));
    });
  });

  group('strategy selection', () {
    final client = http.Client();
    final soap = SoapClient(client);

    test('Cambridge CXNv2 uses its playlist extension', () {
      final devices = UpnpDevice.parseAll(
          File('test/fixtures/cxnv2-device.xml').readAsStringSync(), Uri.parse('http://r/d.xml'));
      final r = MediaRenderer.fromDevices(devices, soap, client)!;
      expect(r.strategy, QueueStrategy.playlistExtension);
      expect(r.holdsQueue, isTrue);
    });

    test('OpenHome wins, even when its services are on an embedded device', () {
      const xml = '<root xmlns="urn:schemas-upnp-org:device-1-0"><device>'
          '<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>'
          '<friendlyName>Living Room</friendlyName><UDN>uuid:avt</UDN><serviceList>'
          '<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>'
          '<controlURL>/avt</controlURL><eventSubURL>/e</eventSubURL><SCPDURL>/s</SCPDURL></service>'
          '</serviceList><deviceList><device>'
          '<deviceType>urn:av-openhome-org:device:Source:1</deviceType>'
          '<friendlyName>Living Room:Streamer</friendlyName><UDN>uuid:oh</UDN><serviceList>'
          '<service><serviceType>urn:av-openhome-org:service:Playlist:1</serviceType>'
          '<controlURL>/pl</controlURL><eventSubURL>/e</eventSubURL><SCPDURL>/s</SCPDURL></service>'
          '</serviceList></device></deviceList></device></root>';
      final r = MediaRenderer.fromDevices(UpnpDevice.parseAll(xml, Uri.parse('http://r/d.xml')), soap, client)!;
      expect(r.strategy, QueueStrategy.openHome);
      expect(r.name, 'Living Room');
      expect(r.udns, {'uuid:avt', 'uuid:oh'});
    });

    test('a plain AVTransport renderer is phone-held', () {
      const xml = '<root xmlns="urn:schemas-upnp-org:device-1-0"><device>'
          '<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>'
          '<friendlyName>TV</friendlyName><UDN>uuid:tv</UDN><serviceList>'
          '<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>'
          '<controlURL>/avt</controlURL><eventSubURL>/e</eventSubURL><SCPDURL>/s</SCPDURL></service>'
          '</serviceList></device></root>';
      final r = MediaRenderer.fromDevices(UpnpDevice.parseAll(xml, Uri.parse('http://r/d.xml')), soap, client)!;
      expect(r.strategy, QueueStrategy.avTransport);
      expect(r.holdsQueue, isFalse);
    });
  });

  test('IdArray decoding matches what the CXNv2 returned', () {
    expect(decodeIdArray(b64([13998752, 8380304])), [13998752, 8380304]);
    expect(decodeIdArray(''), isEmpty);
  });

  group('queue snapshot', () {
    test('round-trips entries with full metadata', () {
      final snap = QueueSnapshot(
          outputId: 'uuid:x', entries: [entry(1, serverUdn: 'uuid:library'), entry(2)], index: 1,
          position: const Duration(seconds: 42));
      expect(snap.encode(), isNot(contains('serverUdn')));
      final back = QueueSnapshot.decode(snap.encode(includeServerUdn: true))!;
      expect(back.outputId, 'uuid:x');
      expect(back.index, 1);
      expect(back.position, const Duration(seconds: 42));
      expect(back.entries.map((e) => e.item.composer), ['Composer 1', 'Composer 2']);
      expect(back.entries.map((e) => e.item.serverUdn), ['uuid:library', null]);
      expect(back.entries[1].resource.uri.toString(), 'http://server/track2.flac');
      expect(back.entries[1].resource.mimeType, 'audio/flac');
    });

    test('keeps the order to go back to when shuffled, and none otherwise', () {
      final shuffled = QueueSnapshot(
          outputId: 'local', entries: [entry(2), entry(1)], index: 0, position: Duration.zero, unshuffled: [1, 0]);
      expect(QueueSnapshot.decode(shuffled.encode())!.unshuffled, [1, 0]);
      final plain = QueueSnapshot(outputId: 'local', entries: [entry(1)], index: 0, position: Duration.zero);
      expect(QueueSnapshot.decode(plain.encode())!.unshuffled, isNull);
    });

    test('garbage or another version decodes to null', () {
      expect(QueueSnapshot.decode('not json'), isNull);
      expect(QueueSnapshot.decode('{"v": 99}'), isNull);
    });
  });
}
