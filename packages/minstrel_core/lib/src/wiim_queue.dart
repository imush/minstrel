import 'dart:convert';

import 'package:xml/xml.dart';

import 'device.dart';
import 'didl.dart';
import 'openhome.dart';
import 'renderer_held_queue.dart';
import 'renderer_queue.dart';
import 'services.dart';
import 'soap.dart';
import 'xml_util.dart';

/// WiiMu PlayQueue addresses occurrences by one-based position, even if a
/// server URL or the track's own Id occurs several times in the same queue.
class WiimQueueBackend implements BatchPlaylistBackend {
  static const serviceTypePrefix = 'urn:schemas-wiimu-com:service:PlayQueue:';
  static const _name = 'CurrentQueue';
  static const _named = {'QueueName': _name};
  static const _actions = {
    'CreateQueue', 'BrowseQueue', 'GetQueueIndex', 'PlayQueueWithIndex',
    'SetQueueLoopMode', 'AppendTracksInQueueEx', 'MoveTracksInQueue', 'RemoveTracksInQueue', 'DeleteQueue',
  };

  final SoapClient _soap;
  final UpnpService service;
  final AVTransport transport;
  final _tracks = <PlaylistEntry>[];
  int _nextId = 0;
  int _loopMode = 4;
  bool _started = false;

  WiimQueueBackend(this._soap, this.service, this.transport);

  Future<({bool supported, bool shuffle})> supported() async {
    final actions = await _soap.actionNames(service.scpdUrl, retryOnDisconnect: true, missingIsEmpty: true);
    return (supported: actions.containsAll(_actions), shuffle: actions.contains('GetQueueLoopMode'));
  }

  Future<Map<String, String>> _call(String action, [Map<String, Object> args = _named]) =>
      _soap.invoke(service.controlUrl, service.serviceType, action, args,
          retryOnDisconnect: const {'BrowseQueue', 'GetQueueIndex', 'GetQueueLoopMode'}.contains(action));

  // Metadata is text within the PlayList XML. SoapClient escapes the outer
  // QueueContext separately. Preserve the artwork routing in QueueEntry.didl.
  String _context(List<QueueEntry> entries, {int startIndex = 0, int idBase = 0}) {
    final tracks = StringBuffer();
    for (final (index, entry) in entries.indexed) {
      final n = index + 1;
      final didl = entry.item.resources.length > 1 ? itemXmlWithResource(entry.didl, entry.resource) : entry.didl;
      tracks.write('<Track$n><URL>${xmlEscape(entry.resource.uri.toString())}</URL>'
          '<Metadata>${xmlEscape(didl)}</Metadata><Source>OnlineMusic</Source><Id>${idBase + n}</Id></Track$n>');
    }
    return '<?xml version="1.0"?><PlayList><ListName>$_name</ListName><ListInfo>'
        '<QueueVersion>2.0</QueueVersion><Radio>0</Radio><SourceName>Local</SourceName><PicUrl></PicUrl>'
        '<TotalNumber>${entries.length}</TotalNumber><TrackNumber>${entries.length}</TrackNumber>'
        '<LastPlayIndex>${startIndex + 1}</LastPlayIndex></ListInfo><Tracks>$tracks</Tracks></PlayList>';
  }

  @override
  Future<List<int>> load(List<QueueEntry> entries, int startIndex, {void Function(WiiMHandoff)? onPlayRequested}) async {
    RangeError.checkValidIndex(startIndex, entries);
    _started = false;
    _tracks.clear();
    // A large SOAP body can close the connection without a fault. Account
    // for both layers of XML escaping and leave space for the envelope.
    for (int offset = 0; offset < entries.length;) {
      var end = (offset + 32).clamp(0, entries.length);
      String context;
      while (true) {
        final start = offset == 0 && startIndex < end ? startIndex : 0;
        context = _context(entries.sublist(offset, end), startIndex: start, idBase: offset);
        if (end == offset + 1 || utf8.encode(xmlEscape(context)).length <= 14000) break;
        end = offset + (end - offset) ~/ 2;
      }
      if (offset == 0) {
        await _call('CreateQueue', {'QueueContext': context});
        // CurrentQueue inherits the previous list's shuffle, even across
        // sessions. Restore upload order before appending or addressing it.
        if (shuffled) _loopMode = _loopMode == 2 ? 0 : 4;
        await _applyLoopMode(_loopMode);
      } else {
        await _append(context, offset);
      }
      offset = end;
    }
    final list = await _browse();
    if (list.length != entries.length || list.indexed.any((pair) =>
        normaliseUri(pair.$2.uri.toString()) != normaliseUri(entries[pair.$1].resource.uri.toString()))) {
      throw const FormatException('WiiM did not return the complete queue in order');
    }
    _remember(list);
    onPlayRequested?.call(WiiMHandoff({for (final (i, track) in list.indexed) track.id: entries[i]}, list[startIndex].id));
    await start(_tracks[startIndex].id);
    return [for (final track in _tracks) track.id];
  }

  Future<List<PlaylistEntry>> _browse() async {
    final xml = (await _call('BrowseQueue'))['QueueContext'];
    if (xml == null) throw const FormatException('Missing WiiM queue context');
    if (xml.trim().isEmpty) return [];
    final root = XmlDocument.parse(xml).rootElement;
    final tracks = root.child('Tracks');
    // BrowseQueue addresses CurrentQueue, but its ListName can be the playing album title.
    if (root.name.local != 'PlayList' || root.childText('ListName') == null || tracks == null) {
      throw const FormatException('Invalid WiiM queue');
    }
    if (!_isLibrarySource(root.child('ListInfo')?.childText('SourceName'))) return [];
    final result = <PlaylistEntry>[];
    for (final child in tracks.childElements) {
      if (!_isLibrarySource(child.childText('Source'))) return [];
      final uri = Uri.tryParse(child.childText('URL') ?? '');
      if (child.name.local != 'Track${result.length + 1}' || uri == null || !uri.hasScheme) {
        throw const FormatException('Invalid WiiM queue entry');
      }
      final id = int.tryParse(child.childText('Id') ?? '') ?? 0;
      result.add(PlaylistEntry(id, uri, child.childText('Metadata') ?? ''));
    }
    return result;
  }

  // Provider-owned queues can expose matching stream URLs that aren't transferable.
  // Legacy lists without a source still go through the transport and URI checks.
  static bool _isLibrarySource(String? source) =>
      source == null || const {'local', 'onlinemusic', 'upnpserver', 'upnp', 'dlna'}.contains(source.toLowerCase());

  // Older queues can have missing or repeated Ids. Keep them addressable
  // by position, but never guess which duplicate moved during a shuffle.
  @override
  bool hasStableIds = true;

  void _remember(List<PlaylistEntry> list) {
    final ids = <int>{};
    hasStableIds = list.every((e) => e.id > 0 && ids.add(e.id));
    _nextId = 0;
    for (final e in list) {
      if (hasStableIds && e.id > _nextId) _nextId = e.id;
      _tracks.add(hasStableIds ? e : PlaylistEntry(++_nextId, e.uri, e.metadata));
    }
  }

  @override
  Future<List<PlaylistEntry>> readList() async {
    _started = false;
    _tracks.clear();
    try {
      _remember(await _browse());
    } on UpnpActionException catch (e) {
      if (e.code != 501) rethrow; // No CurrentQueue on an idle WiiM.
    }
    return List.unmodifiable(_tracks);
  }

  int _position(int id) {
    final index = _tracks.indexWhere((track) => track.id == id);
    if (index < 0) throw StateError('WiiM queue entry no longer available');
    return index + 1;
  }

  @override
  Future<void> prepare() async {}

  @override
  Future<void> clear() async {
    await _call('DeleteQueue');
    _tracks.clear();
    _started = false;
  }

  Future<void> _append(String context, int end) async {
    await _call('AppendTracksInQueueEx', {
      'QueueContext': context,
      'Direction': 0,
      'StartIndex': end,
      'Play': 0,
      'Action': '',
    });
  }

  @override
  Future<int> insert(int afterId, QueueEntry entry) async {
    final at = afterId == 0 ? 0 : _position(afterId);
    // Direction 1 inserts after the playing track on LinkPlay 5.2, ignoring
    // StartIndex. Append to the end, then move that occurrence by position.
    final end = _tracks.length;
    await _append(_context([entry], idBase: _nextId), end);
    if (at != end) {
      await _call('MoveTracksInQueue', {..._named, 'IndexList': end + 1, 'ToIndex': at + 1});
    }
    final track = PlaylistEntry(++_nextId, entry.resource.uri, entry.didl);
    _tracks.insert(at, track);
    return track.id;
  }

  @override
  Future<void> remove(int id) async {
    final position = _position(id);
    await _call('RemoveTracksInQueue', {..._named, 'RangStart': position, 'RangEnd': position, 'Action': ''});
    _tracks.removeAt(position - 1);
  }

  @override
  Future<void> start(int id) async {
    await _call('PlayQueueWithIndex', {..._named, 'Index': _position(id)});
    _started = true;
    await _applyLoopMode(_loopMode);
  }

  @override
  Future<bool> startAt(int position, int id) async {
    if (_position(id) != position + 1) throw StateError('WiiM queue position changed');
    await start(id);
    return true;
  }

  @override
  Future<bool> jump(int from, int to, int toId) => startAt(to, toId);

  Future<void> _applyLoopMode(int mode) async {
    await _call('SetQueueLoopMode', {'LoopMode': mode});
  }

  @override
  bool get shuffled => _loopMode == 2 || _loopMode == 3;

  @override
  Future<void> readMode() async {
    final value = int.tryParse((await _call('GetQueueLoopMode', const {}))['LoopMode'] ?? '');
    if (value == null || value < 0 || value > 4) throw const FormatException('Invalid WiiM loop mode');
    _loopMode = value;
  }

  @override
  Future<void> setQueueRepeat(QueueRepeat mode, {required bool apply, bool shuffle = false}) async {
    final next = switch (mode) {
      QueueRepeat.off => shuffle ? 3 : 4,
      QueueRepeat.all => shuffle ? 2 : 0,
      QueueRepeat.one => 1,
    };
    if (apply) await _applyLoopMode(next);
    _loopMode = next;
  }

  @override
  Future<({List<int> ids, int index})> readOrder() async {
    final requested = _loopMode;
    await readMode();
    if (requested != _loopMode) throw const FormatException('WiiM loop mode changed');
    final list = await _browse();
    if (!samePlaylist(list, {for (final t in _tracks) t.id: t.uri})) {
      throw const FormatException('WiiM returned a different queue');
    }
    final index = await _queueIndex();
    if (index < 0) throw const FormatException('Invalid WiiM queue index');
    _tracks
      ..clear()
      ..addAll(list);
    return (ids: [for (final t in list) t.id], index: index);
  }

  @override
  Future<bool> setRepeat(bool on) async {
    await setQueueRepeat(on ? QueueRepeat.all : QueueRepeat.off, apply: _started);
    return true;
  }

  @override
  Future<void> play() => transport.play();
  @override
  Future<void> pause() => transport.pause();
  @override
  Future<void> stop() => transport.stop();
  @override
  Future<void> seek(Duration position) => transport.seek(position);

  Future<int> _queueIndex() async {
    final queue = await _call('GetQueueIndex');
    final index = int.tryParse(queue['CurrentIndex'] ?? '') ?? 0;
    final count = int.tryParse(queue['TrackNums'] ?? '');
    return count == _tracks.length && index > 0 && index <= _tracks.length ? index - 1 : -1;
  }

  @override
  Future<PlaylistPoll> poll() async {
    final state = await transport.transportState();
    if (_tracks.isEmpty) return PlaylistPoll(state, Duration.zero, null);
    final pos = await transport.positionInfo();
    final index = await _queueIndex();
    final uri = pos.trackUri;
    // WiiM may retain the old queue while another input is playing.
    final track = index < 0 ? null : _tracks[index];
    final noUri = uri == null || uri.isEmpty;
    final confirmed = track != null && (noUri
        ? _hasAudioResource(pos.trackMetadata, track.uri.toString())
        : normaliseUri(uri) == normaliseUri(track.uri.toString()) || _hasAudioResource(track.metadata, uri));
    final matches = confirmed || (track != null && noUri && (_started || state == TransportState.stopped));
    return PlaylistPoll(state, pos.position ?? Duration.zero, pos.duration,
        currentId: matches ? _tracks[index].id : -1, currentUri: uri, trackConfirmed: confirmed);
  }

  // An external queue can retain all formats offered by the server.
  static bool _hasAudioResource(String? metadata, String uri) {
    if (metadata == null || metadata.isEmpty) return false;
    try {
      final item = parseDidlLite(metadata).whereType<DidlItem>().firstOrNull;
      final target = normaliseUri(uri);
      return item != null && item.resources.any((r) =>
          (r.mimeType?.startsWith('audio/') ?? true) && normaliseUri(r.uri.toString()) == target);
    } on XmlException {
      return false;
    }
  }
}
