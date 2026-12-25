import 'dart:async';

import 'openhome.dart';
import 'queue_snapshot.dart';
import 'renderer_queue.dart';
import 'services.dart';

/// What a renderer reports when polled. Renderers identify the current
/// track either by playlist id (OpenHome) or by URI (AVTransport).
class PlaylistPoll {
  final TransportState state;
  final int? currentId;
  final String? currentUri;
  final bool trackConfirmed;
  final Duration position;
  final Duration? duration;

  const PlaylistPoll(this.state, this.position, this.duration,
      {this.currentId, this.currentUri, this.trackConfirmed = true});

  bool get inconclusive => state == TransportState.transitioning || state == TransportState.unknown;
}

/// The protocol-specific part of a renderer-side playlist.
abstract interface class PlaylistBackend {
  /// Readies the device, e.g. switching an OpenHome product to its
  /// Playlist source.
  Future<void> prepare();
  Future<void> clear();

  /// Inserts after [afterId] (0 = at the start) and returns the new id.
  Future<int> insert(int afterId, QueueEntry entry);

  Future<void> remove(int id);

  /// The whole renderer-side playlist, in order.
  Future<List<PlaylistEntry>> readList();

  /// Starts playing the first track of a freshly loaded list.
  Future<void> start(int id);

  /// Moves from list position [from] to [to] (track id [toId]). Returns
  /// false if the backend can't do this cheaply, in which case the queue is
  /// reloaded from [to].
  Future<bool> jump(int from, int to, int toId);

  /// Starts playing list position [position] (track id [id]) from a
  /// stop. Returns false if the backend can't, and the queue is reloaded
  /// from there instead.
  Future<bool> startAt(int position, int id);

  /// Asks the renderer to go round its list by itself. Returns false if it
  /// can't, and the queue then starts it again when it stops at the end.
  Future<bool> setRepeat(bool on);

  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<PlaylistPoll> poll();
}

/// A device that accepts a whole list and starts it at a specified position.
abstract interface class BatchPlaylistBackend implements PlaylistBackend {
  Future<List<int>> load(List<QueueEntry> entries, int startIndex, {void Function(WiiMHandoff)? onPlayRequested});
  Future<void> setQueueRepeat(QueueRepeat mode, {required bool apply, bool shuffle = false});
  bool get hasStableIds;
  /// Whether a session can adopt a list made by a different controller.
  bool get followExternal;
  bool get shuffled;
  Future<void> readMode();
  Future<({List<int> ids, int index})> readOrder();
}

/// Device occurrence IDs read back after a complete upload, just before Play.
class WiiMHandoff {
  final Map<int, QueueEntry> entries;
  final int targetId;

  WiiMHandoff(Map<int, QueueEntry> entries, this.targetId) : entries = Map.unmodifiable(entries);

  bool _matches(List<PlaylistEntry> list) {
    if (!samePlaylist(list, {for (final e in entries.entries) e.key: e.value.resource.uri})) return false;
    return list.every((track) {
      final entry = entries[track.id]!;
      // A replacement may reuse positions and URLs for different DIDL items.
      // The renderer can omit fields that were present in the upload.
      final live = entry.withRendererMetadata(track.metadata).item;
      return (entry.item.id.isEmpty || live.id == entry.item.id) &&
          (entry.item.refId == null || live.refId == entry.item.refId);
    });
  }
}

/// A queue held by the renderer itself. The renderer advances through the
/// tracks on its own, so playback continues while the phone sleeps, loses
/// Wi-Fi or is switched off. The phone only loads the list and follows
/// along.
///
/// Except for whole-list backends the list loads from the start track onward (going back
/// before it reloads), and the first track starts playing before the rest
/// are inserted, so a long album starts as quickly as a single track.
class RendererHeldQueue implements RendererQueue {
  final PlaylistBackend backend;
  final Duration pollInterval;
  final bool nativeShuffle;
  final Future<bool> Function()? externalInputActive;
  final Future<({bool external, int? playingVolume})> Function()? _readInput;
  bool _shuffle = false;
  bool _changingOrder = false;
  bool _needsOrder = false;

  /// A native mode change can move the playing occurrence without a skip.
  void Function(List<QueueEntry>, int)? onOrderChanged;
  bool get supportsShuffle => nativeShuffle && backend is BatchPlaylistBackend &&
      (backend as BatchPlaylistBackend).hasStableIds;

  /// Upper bound on tracks sent to the renderer at once; many renderers cap
  /// their playlists at around 1000.
  final int maxLoaded;

  final _status = StreamController<RendererStatus>.broadcast();
  RendererStatus _last = RendererStatus.idle;

  List<QueueEntry> _queue = [];
  bool _importedQueue = false;
  int _base = 0; // queue index of the renderer's first track
  final List<int> _ids = []; // renderer ids for _queue[_base...]
  int _index = -1;
  int _generation = 0; // bumped on reload, to stop stale inserts
  int _unknownPolls = 0;
  QueueEntry? _playingEntry;
  bool _polling = false;
  Timer? _timer;
  QueueRepeat _repeat = QueueRepeat.off;
  bool _renderRepeats = false; // the renderer goes round the list itself
  bool _stopped = true; // stopped by us, not by reaching the end
  TransportState _lastState = TransportState.noMediaPresent;
  int _moves = 0; // bumped whenever we move playback; see [_poll]

  /// Playlist edits run one at a time, in order: each depends on the ids
  /// the previous one produced.
  Future<void> _tail = Future.value();

  RendererHeldQueue(this.backend,
      {this.pollInterval = const Duration(seconds: 1), this.maxLoaded = 1000, this.nativeShuffle = false,
      Future<bool> Function()? externalInputActive,
      Future<({bool external, int? playingVolume})> Function()? readInput})
      : _readInput = readInput,
        externalInputActive = readInput == null ? externalInputActive : (() async => (await readInput()).external);

  @override
  Stream<RendererStatus> get status => _status.stream;
  @override
  RendererStatus get current => _last;
  @override
  List<QueueEntry> get queue => List.unmodifiable(_queue);

  /// The last attachment used the renderer's list instead of a saved queue
  /// or a confirmed handoff.
  bool get importedQueue => _importedQueue;

  bool get _ownOnly => backend is BatchPlaylistBackend && !(backend as BatchPlaylistBackend).followExternal;

  @override
  int get index => _index;
  /// Confirms the occurrence a handoff started, including after native shuffle.
  bool isPlaying(QueueEntry entry) => _last.state == TransportState.playing &&
      !_last.connectionLost && !_last.detached && identical(_playingEntry, entry);

  @override
  bool get heldByRenderer => true;

  Future<T> _serial<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    _tail = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  int get _loadedEnd => _base + _ids.length;
  bool get _hasRoom => backend is BatchPlaylistBackend || _ids.length < maxLoaded;

  @override
  Future<void> playQueue(List<QueueEntry> entries,
      {int startIndex = 0, bool? shuffle, void Function(WiiMHandoff)? onPlayRequested}) {
    _generation++; // stop any fill in progress before queueing behind it
    return _serial(() async {
      _queue = List.of(entries);
      _importedQueue = false;
      _shuffle = shuffle ?? _shuffle;
      if (_queue.isEmpty) return backend.stop();
      await _load(startIndex.clamp(0, _queue.length - 1), onPlayRequested: onPlayRequested, explicitPlay: true);
    });
  }

  @override
  Future<bool> attach(List<QueueEntry> saved,
      {bool? shuffle, bool? includeStopped, WiiMHandoff? handoff}) => _serial(() async {
        if (_ownOnly && handoff == null && saved.isEmpty) return false;
        final list = await backend.readList();
        final batch = backend is BatchPlaylistBackend;
        if (list.isEmpty) return false;
        if (handoff != null) {
          if (!batch || !(backend as BatchPlaylistBackend).hasStableIds || !handoff._matches(list)) return false;
          // Read the playing occurrence last, immediately before adopting or stopping it.
          if (nativeShuffle) await (backend as BatchPlaylistBackend).readMode();
        }
        final p = await backend.poll();
        if (externalInputActive != null && await externalInputActive!()) return false;
        if (handoff != null && (p.state != TransportState.playing || !p.trackConfirmed || p.currentId != handoff.targetId)) {
          return false;
        }
        if (batch) {
          // A background reconnect must retry an inconclusive read rather
          // than park the current session on a transient track change.
          if (_ownOnly && handoff == null && p.inconclusive && !p.trackConfirmed) {
            throw const FormatException('WiiM has not reported the current track yet');
          }
          if (p.state == TransportState.noMediaPresent || (includeStopped == false && p.state == TransportState.stopped)) return false;
          // CurrentQueue can survive a source switch. GetQueueIndex alone
          // can't prove that its track is the one AVTransport is playing.
          if (p.state == TransportState.unknown || !list.any((e) => e.id == p.currentId)) return false;
        }
        if (nativeShuffle && batch) {
          final device = backend as BatchPlaylistBackend;
          if (handoff == null) await device.readMode();
          _shuffle = device.shuffled || (_repeat == QueueRepeat.one && (shuffle ?? _shuffle));
        }
        if (_status.isClosed) return false;
        final base = batch && list.length != saved.length
            ? -1
            : _findSlice(saved, [for (final e in list) normaliseUri(e.uri.toString())]);
        if (_ownOnly && handoff == null && base < 0) return false;
        _needsOrder = false;
        final generation = ++_generation;
        if (handoff != null) {
          _queue = [for (final track in list) handoff.entries[track.id]!];
          _base = 0;
        } else if (base >= 0) {
          _queue = List.of(saved);
          if (batch && !_ownOnly) {
            for (final (i, track) in list.indexed) {
              _queue[i] = saved[i].withRendererMetadata(track.metadata);
            }
          }
          _base = base;
        } else {
          // Changed elsewhere since we saved it: the renderer's list wins.
          _queue = [for (final e in list) queueEntryFromMetadata(e.uri, e.metadata)];
          _base = 0;
        }
        _importedQueue = handoff == null && base < 0;
        _ids
          ..clear()
          ..addAll(list.map((e) => e.id));

        final at = _observeTrack(p);
        // A stored playlist can outlive a change of input. Only continue
        // a matching slice with an active track. WiiM owns its full list.
        _stopped = batch || base < 0 || at < 0 || !p.trackConfirmed || !p.state.isActive;
        if (_ownOnly) _lastState = p.state;
        _index = _base + (at >= 0 ? at : 0);
        _unknownPolls = 0;
        _emit(RendererStatus(
            state: p.state, index: _index, position: p.position, duration: p.duration ?? _queue[_index].item.duration));
        _timer ??= Timer.periodic(pollInterval, (_) => _poll());
        // The saved queue may run past what the renderer was given.
        if (!_stopped) unawaited(_fill(generation));
        return true;
      });

  /// Where [uris] occur as a contiguous run in [saved], or -1.
  static int _findSlice(List<QueueEntry> saved, List<String> uris) {
    for (var k = 0; k + uris.length <= saved.length; k++) {
      var match = true;
      for (var j = 0; j < uris.length && match; j++) {
        match = normaliseUri(saved[k + j].resource.uri.toString()) == uris[j];
      }
      if (match) return k;
    }
    return -1;
  }

  Future<void> _load(int start, {void Function(WiiMHandoff)? onPlayRequested, bool explicitPlay = false}) async {
    final generation = ++_generation;
    _stopped = false;
    _moves++;
    _ids.clear();
    _needsOrder = false;
    if (backend case final BatchPlaylistBackend batch) {
      _base = 0;
      // A previous queue may still have a poll timer. Its empty ID list
      // during a multi-request upload is not a change of controller.
      _changingOrder = true;
      try {
        // Only a playback request may take the input back, never a poll,
        // reconnect, repeat or queue edit.
        if (externalInputActive case final check? when explicitPlay) {
          final away = await check();
          if (away && generation == _generation) await batch.prepare();
          if (generation != _generation) return;
        }
        _ids.addAll(await batch.load(_queue, start, onPlayRequested: onPlayRequested));
      } finally {
        _changingOrder = false;
      }
    } else {
      _base = start;
      await backend.prepare();
      await backend.clear();
      final first = await backend.insert(0, _queue[start]);
      _ids.add(first);
      await backend.start(first);
    }
    _moves++; // Discard observations made while replacing the previous queue.
    _unknownPolls = 0;
    _playingEntry = null;
    _index = start;
    _emit(RendererStatus(
        state: TransportState.transitioning,
        index: start,
        position: Duration.zero,
        duration: _queue[start].item.duration));
    _timer ??= Timer.periodic(pollInterval, (_) => _poll());
    if (_shuffle && supportsShuffle) {
      if (_repeat == QueueRepeat.one) {
        // A transferred queue may have been shuffled on the previous output.
        onOrderChanged?.call(queue, _index);
      } else {
        await _applyModes(backend as BatchPlaylistBackend);
      }
    }
    if (backend is! BatchPlaylistBackend) unawaited(_fill(generation));
  }

  /// Inserts the remaining tracks behind the ones already loaded, one per
  /// turn so that edits made meanwhile slot in between.
  Future<void> _fill(int generation) async {
    try {
      while (await _serial(() async {
        if (generation != _generation) return false;
        if (!_hasRoom) return false;
        if (_loadedEnd < _queue.length) {
          _ids.add(await backend.insert(_ids.isEmpty ? 0 : _ids.last, _queue[_loadedEnd]));
          return true;
        }
        // Going round the queue needs the tracks before the one it was
        // loaded from, too: put them in front.
        if ((_repeat == QueueRepeat.all || backend is BatchPlaylistBackend) &&
            _base > 0 && _ids.isNotEmpty) {
          _ids.insert(0, await backend.insert(0, _queue[_base - 1]));
          _base--;
          return true;
        }
        return false;
      })) {}
    } on Object {
      // The renderer refused a track or went away; it keeps what it has,
      // and skipping past the end reloads from there.
    }
  }

  @override
  Future<void> insert(int at, List<QueueEntry> entries) => _serial(() async {
        if (entries.isEmpty) return;
        at = at.clamp(0, _queue.length);
        final wasFullyLoaded = _loadedEnd >= _queue.length;
        _queue.insertAll(at, entries);
        if (_index >= 0 && at <= _index) _index += entries.length;
        if (at < _base || (at == _base && backend is! BatchPlaylistBackend)) {
          // Before the loaded part: kept by the phone, sent if skipped back to.
          _base += entries.length;
        } else if (at <= _loadedEnd && _hasRoom) {
          var pos = at - _base;
          var after = pos == 0 ? 0 : _ids[pos - 1];
          for (final e in entries) {
            after = await backend.insert(after, e);
            _ids.insert(pos++, after);
          }
        } else if (wasFullyLoaded) {
          unawaited(_fill(_generation));
        }
      });

  @override
  Future<void> removeAt(int at) => _serial(() async {
        if (at < 0 || at >= _queue.length) return;
        if (at >= _base && at < _loadedEnd) {
          await backend.remove(_ids.removeAt(at - _base));
        } else if (at < _base) {
          _base--;
        }
        _queue.removeAt(at);
        if (at < _index) _index--;
        // Removing the current track: the renderer moves on by itself, and
        // the next poll finds where.
      });

  @override
  Future<void> move(int from, int to) => _serial(() async {
        if (from == _index || from < 0 || from >= _queue.length) return;
        to = to.clamp(0, _queue.length - 1);
        final e = _queue[from];
        // Playlists have no move: delete and re-insert.
        if (from >= _base && from < _loadedEnd) {
          await backend.remove(_ids.removeAt(from - _base));
        } else if (from < _base) {
          _base--;
        }
        _queue.removeAt(from);
        if (from < _index) _index--;

        _queue.insert(to, e);
        if (to <= _index) _index++;
        if (to < _base || (to == _base && _index != _base && backend is! BatchPlaylistBackend)) {
          _base++;
        } else if (to <= _loadedEnd) {
          final pos = to - _base;
          final id = await backend.insert(pos == 0 ? 0 : _ids[pos - 1], e);
          _ids.insert(pos, id);
        }
      });

  @override
  Future<void> reorder(List<QueueEntry> entries, int index) {
    final generation = ++_generation; // stop a fill in the old order
    return _serial(() async {
      final at = _index - _base;
      if (at < 0 || at >= _ids.length || index < 0 || index >= entries.length) {
        // Nothing loaded to keep playing; the next load uses the new order.
        _queue = List.of(entries);
        _index = index;
        return;
      }
      _moves++;
      final current = _ids[at];
      final old = [..._ids]..removeAt(at);
      _queue = List.of(entries);
      _index = index;
      _base = index;
      _ids
        ..clear()
        ..add(current);
      _emit(_last.copyWith(index: index));
      // The new next track first, so that the renderer never moves on to
      // one from the old order; then out with the old, in with the rest.
      if (index + 1 < _queue.length) _ids.add(await backend.insert(current, _queue[index + 1]));
      for (final id in old) {
        await backend.remove(id);
      }
      unawaited(_fill(generation));
    });
  }

  Future<void> setShuffle(bool on) => _serial(() async {
        if (!supportsShuffle) throw UnsupportedError('Renderer does not support native shuffle');
        final previous = _shuffle;
        _shuffle = on;
        try {
          await _applyModes(backend as BatchPlaylistBackend);
        } on Object {
          if (!_needsOrder) _shuffle = previous;
          rethrow;
        }
      });

  Future<void> _applyModes(BatchPlaylistBackend batch) async {
    // Repeat one temporarily takes precedence. The device returns to its
    // original order and shuffles again when leaving that mode.
    final shuffle = supportsShuffle && _shuffle && _repeat != QueueRepeat.one;
    final apply = _ids.isNotEmpty;
    _changingOrder = true;
    _moves++;
    try {
      final changed = apply && batch.shuffled != shuffle;
      await batch.setQueueRepeat(_repeat, apply: apply, shuffle: apply && shuffle);
      _renderRepeats = true;
      if (changed || _needsOrder) await _syncOrder(batch);
    } finally {
      _moves++;
      _changingOrder = false;
    }
  }

  Future<void> _syncOrder(BatchPlaylistBackend batch) async {
    _needsOrder = true;
    final (:ids, :index) = await batch.readOrder();
    final entries = {for (final (i, id) in _ids.indexed) id: _queue[i]};
    _queue = [for (final id in ids) entries[id]!];
    _ids
      ..clear()
      ..addAll(ids);
    _index = index;
    _unknownPolls = 0;
    _needsOrder = false;
    _emit(_last.copyWith(index: index));
    onOrderChanged?.call(queue, index);
  }

  @override
  Future<void> setRepeat(QueueRepeat mode) => _serial(() async {
        _repeat = mode;
        try {
          if (backend case final BatchPlaylistBackend batch) {
            // Session setup can precede a read-only attach. Only change the
            // device after we have loaded or confirmed the current list.
            await _applyModes(batch);
          } else {
            _renderRepeats = await backend.setRepeat(mode == QueueRepeat.all);
          }
        } on Object {
          _renderRepeats = false;
        }
        if (mode == QueueRepeat.all && _ids.isNotEmpty) unawaited(_fill(_generation));
      });

  @override
  Future<void> skipTo(int i) => _serial(() async {
        _stopped = false;
        if (i < 0 || i >= _queue.length) return;
        _moves++;
        final from = _index - _base;
        final to = i - _base;
        if (to >= 0 && to < _ids.length && from >= 0 && await backend.jump(from, to, _ids[to])) {
          _moves++; // and again: a poll may have started during the jump
          _index = i;
          _emit(_last.copyWith(index: i, position: Duration.zero));
        } else {
          await _load(i);
        }
      });

  @override
  Future<void> next() => skipTo(_index + 1);

  @override
  Future<void> previous() async {
    if (_last.position > const Duration(seconds: 3) || _index <= 0) {
      await seek(Duration.zero);
    } else {
      await skipTo(_index - 1);
    }
  }

  @override
  Future<void> play() async {
    if (_index < 0) return;
    _stopped = false;
    await backend.play();
    _timer ??= Timer.periodic(pollInterval, (_) => _poll());
  }

  @override
  Future<void> pause() async {
    final moves = _moves;
    await backend.pause();
    // A skip just after Pause must not start audio before the next poll.
    if (_moves != moves || _last.detached || _last.state != TransportState.playing) return;
    _moves++; // Discard a playing poll already in flight.
    _lastState = TransportState.paused;
    _emit(_last.copyWith(state: _lastState));
  }
  @override
  Future<void> stop() {
    _stopped = true;
    if (_ownOnly) _lastState = TransportState.stopped;
    return backend.stop();
  }

  @override
  Future<void> seek(Duration position) => backend.seek(position);

  void _unconfirmedPoll() {
    if (++_unknownPolls < 3) return;
    _detach();
  }

  void _detach() {
    _playingEntry = null;
    _needsOrder = false;
    _emit(_last.copyWith(detached: true, connectionLost: false));
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _poll() async {
    if (_polling || _changingOrder) return;
    _polling = true;
    try {
      // CurrentQueue, URI and PLAYING may all survive a switch to TV or Connect.
      // Leave that input alone, including its clock and repeat behaviour.
      int? playingVolume;
      if (externalInputActive case final check?) {
        final before = _moves;
        final input = _readInput == null ? (external: await check(), playingVolume: null) : await _readInput();
        playingVolume = input.playingVolume;
        if (before != _moves || _status.isClosed) return;
        if (input.external) {
          // A fresh Play may still be switching the speaker back to Wi-Fi.
          if (_last.state == TransportState.transitioning) {
            _unconfirmedPoll();
          } else {
            _detach();
          }
          return;
        }
      }
      if (_needsOrder) {
        try {
          await _serial(() async {
            if (_needsOrder) await _syncOrder(backend as BatchPlaylistBackend);
          });
        } on FormatException {
          _unconfirmedPoll();
          return;
        }
      }
      final moves = _moves;
      final p = await backend.poll();
      // We moved playback while asking: what came back may be from before.
      if (moves != _moves || _status.isClosed) return;
      final at = _observeTrack(p);
      final ownOnly = _ownOnly;
      if (ownOnly && at < 0) {
        // Never mix an unrelated clock with our last title, even during
        // the grace polls for a gapless transition or a transient URI.
        if (p.inconclusive) {
          _unknownPolls = 0;
        } else {
          _unconfirmedPoll();
        }
        return;
      }
      final before = _index;
      final wasPlaying = _lastState == TransportState.playing;
      _lastState = p.state;
      if (at >= 0) {
        final next = _base + at;
        _unknownPolls = 0;
        if (before >= 0 && next != before && wasPlaying) {
          if (_repeat == QueueRepeat.one && !_stopped) {
            // Moved on by itself: the renderer has no repeat for one track.
            _index = next;
            unawaited(skipTo(before));
            return;
          }
          // WiiM reads transport before the track. A stop or pause can belong
          // to the old occurrence and suspend the phone before the next poll.
          // Remember the state above so only one sample is deferred.
          if (ownOnly && p.trackConfirmed && (p.state == TransportState.stopped || p.state == TransportState.paused)) {
            return;
          }
        }
        _index = next;
      } else if ((p.currentId ?? 0) != 0 || (p.currentUri ?? '').isNotEmpty) {
        _unknownPolls++;
      }
      final detached = _unknownPolls >= 3;
      // A deferred WiiM stop changed the sampled state, but playback only
      // ends once we publish the confirmed stop.
      final ended = p.state == TransportState.stopped && !_stopped &&
          (ownOnly ? _last.state == TransportState.playing : wasPlaying);
      _emit(RendererStatus(
        state: p.state,
        index: _index,
        position: p.position,
        duration: p.duration ?? (_index >= 0 ? _queue[_index].item.duration : null),
        playingVolume: _playingEntry == null ? null : playingVolume,
        detached: detached,
      ));
      if (!detached && (at >= 0 || backend is! BatchPlaylistBackend) && ended) {
        unawaited(_ended());
      }
    } on Object catch (error) {
      // The playlist can change while the renderer is still reachable.
      // Signal loss of the device only for an unanswered network request.
      if (!_last.connectionLost && isRendererConnectionError(error)) {
        _emit(_last.copyWith(connectionLost: true));
      }
    } finally {
      _polling = false;
    }
  }

  /// The renderer stopped by itself at the end of its list: start again
  /// if repeating and it didn't do so by itself.
  Future<void> _ended() => _serial(() async {
        if (_stopped || _ids.isEmpty) return;
        final int target;
        if (_repeat == QueueRepeat.one) {
          target = _index;
        } else if (_repeat == QueueRepeat.all && !_renderRepeats && _index == _queue.length - 1) {
          target = 0;
        } else {
          return;
        }
        final at = target - _base;
        _moves++;
        if (at >= 0 && at < _ids.length && await backend.startAt(at, _ids[at])) {
          _moves++;
          _index = target;
          _emit(_last.copyWith(index: target, position: Duration.zero));
        } else {
          await _load(target);
        }
      });

  int _observeTrack(PlaylistPoll p) {
    final at = p.currentId != null ? _ids.indexOf(p.currentId!) : _positionOfUri(p.currentUri);
    _playingEntry = at >= 0 && p.trackConfirmed && p.state == TransportState.playing ? _queue[_base + at] : null;
    return at;
  }

  int _positionOfUri(String? uri) {
    if (uri == null || uri.isEmpty) return -1;
    final target = normaliseUri(uri);
    for (var i = 0; i < _ids.length; i++) {
      if (normaliseUri(_queue[_base + i].resource.uri.toString()) == target) return i;
    }
    return -1;
  }

  void _emit(RendererStatus s) {
    _last = s;
    if (!_status.isClosed) _status.add(s);
  }

  @override
  Future<void> dispose() async {
    _generation++;
    _timer?.cancel();
    _timer = null;
    await _status.close();
  }
}

/// OpenHome Playlist: id-addressed, with its own transport and Time
/// service.
class OpenHomeBackend implements PlaylistBackend {
  final OhPlaylist playlist;
  final OhTime? time;
  final OhProduct? product;

  OpenHomeBackend(this.playlist, {this.time, this.product});

  @override
  Future<void> prepare() async {
    try {
      await product?.selectPlaylistSource();
    } on Object {
      // Single-source devices may not implement source selection.
    }
  }

  @override
  Future<void> clear() async {
    // The app shuffles by itself; the renderer's own would put it out of
    // step with what the app shows.
    try {
      await playlist.setShuffle(false);
    } on Object {
      // Optional.
    }
    await playlist.deleteAll();
  }

  @override
  Future<bool> startAt(int position, int id) async {
    await playlist.seekId(id);
    return true;
  }

  @override
  Future<bool> setRepeat(bool on) async {
    await playlist.setRepeat(on);
    return on;
  }

  @override
  Future<int> insert(int afterId, QueueEntry e) =>
      playlist.insert(afterId, e.resource.uri, e.didl);
  @override
  Future<void> remove(int id) => playlist.deleteId(id);
  @override
  Future<List<PlaylistEntry>> readList() => playlist.readAll();
  @override
  Future<void> start(int id) => playlist.seekId(id);
  @override
  Future<bool> jump(int from, int to, int toId) async {
    await playlist.seekId(toId);
    return true;
  }

  @override
  Future<void> play() => playlist.play();
  @override
  Future<void> pause() => playlist.pause();
  @override
  Future<void> stop() => playlist.stop();
  @override
  Future<void> seek(Duration position) => playlist.seekSecondAbsolute(position.inSeconds);

  @override
  Future<PlaylistPoll> poll() async {
    final state = switch (await playlist.transportState()) {
      'Playing' => TransportState.playing,
      'Paused' => TransportState.paused,
      'Stopped' => TransportState.stopped,
      'Buffering' => TransportState.transitioning,
      _ => TransportState.unknown,
    };
    final id = await playlist.id();
    final t = await time?.time();
    return PlaylistPoll(state, t?.position ?? Duration.zero,
        t == null || t.duration == Duration.zero ? null : t.duration,
        currentId: id);
  }
}

/// Cambridge StreamMagic: list held by PlaylistExtension, transport through
/// AVTransport. Tested on a CXNv2: Play from stopped starts at the first
/// list entry, Next/Previous step through the list, and the renderer
/// advances by itself. Seek(TRACK_NR) is unreliable, so jumps use
/// Next/Previous.
class PlaylistExtensionBackend implements PlaylistBackend {
  final PlaylistExtension list;
  final AVTransport transport;
  final StreamMagicControl? control;

  /// Beyond this many steps, reloading is quicker than stepping.
  static const maxSteps = 8;

  PlaylistExtensionBackend(this.list, this.transport, {this.control});

  @override
  Future<void> prepare() async {
    try {
      await transport.stop();
    } on Object {
      // Already stopped (701) or idle.
    }
    await _selectMediaPlayer();
  }

  /// Play resumes the selected input, and Spotify Connect switches the unit
  /// to its own whenever a phone nearby connects to it.
  Future<void> _selectMediaPlayer() async {
    final c = control;
    if (c != null && await c.audioSource() != StreamMagicControl.mediaPlayer) {
      await c.setAudioSource(StreamMagicControl.mediaPlayer);
    }
  }

  @override
  Future<void> clear() => list.deleteAll();

  /// Play from a stop starts at the top of the list; nowhere else.
  @override
  Future<bool> startAt(int position, int id) async {
    if (position != 0) return false;
    await play();
    return true;
  }

  @override
  Future<bool> setRepeat(bool on) async => false;

  @override
  Future<int> insert(int afterId, QueueEntry e) =>
      list.insert(afterId, e.resource.uri, e.didl);
  @override
  Future<void> remove(int id) => list.delete(id);
  @override
  Future<List<PlaylistEntry>> readList() => list.readAll();
  @override
  Future<void> start(int id) => transport.play();

  @override
  Future<bool> jump(int from, int to, int toId) async {
    final steps = to - from;
    if (steps == 0 || steps.abs() > maxSteps) return steps == 0;
    for (var i = 0; i < steps.abs(); i++) {
      await (steps > 0 ? transport.next() : transport.previous());
    }
    return true;
  }

  @override
  Future<void> play() async {
    await _selectMediaPlayer();
    await transport.play();
  }

  @override
  Future<void> pause() => transport.pause();
  @override
  Future<void> stop() => transport.stop();
  @override
  Future<void> seek(Duration position) => transport.seek(position);

  @override
  Future<PlaylistPoll> poll() async {
    final state = await transport.transportState();
    final p = await transport.positionInfo();
    return PlaylistPoll(state, p.position ?? Duration.zero, p.duration, currentUri: p.trackUri);
  }
}

/// A native reorder may move occurrences but must preserve every ID and its resource.
bool samePlaylist(List<PlaylistEntry> list, Map<int, Uri> expected) {
  if (list.length != expected.length) return false;
  final seen = <int>{};
  return list.every((e) {
    final uri = expected[e.id];
    return uri != null && seen.add(e.id) && normaliseUri(e.uri.toString()) == normaliseUri(uri.toString());
  });
}

/// Renderers re-escape URLs inconsistently, so URIs are compared decoded.
String normaliseUri(String uri) {
  try {
    return Uri.decodeFull(uri.trim());
  } on ArgumentError {
    return uri.trim();
  }
}

