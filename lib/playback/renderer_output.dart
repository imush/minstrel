import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import 'output.dart';

/// Plays on a UPnP AV renderer. Between the renderer's one-second status
/// polls the position is extrapolated so progress bars move smoothly.
class RendererOutput implements Output {
  final MediaRenderer renderer;
  RendererQueue? _session;
  StreamSubscription<RendererStatus>? _sub;
  final _states = BehaviorSubject<OutputState>.seeded(OutputState.idle);
  final connectionLost = ValueNotifier<bool>(false);
  Timer? _tick;
  DateTime _statusAt = DateTime.now();

  RendererOutput(this.renderer) {
    unawaited(readVolume());
  }

  @override
  String get id => renderer.udn;
  @override
  String get name => renderer.name;
  @override
  bool get isLocal => false;

  @override
  Future<List<ProtocolInfo>> sinks() async {
    final s = await renderer.sinks();
    // A renderer that doesn't report formats almost always takes these.
    return s.isNotEmpty
        ? s
        : ProtocolInfo.parseList('http-get:*:audio/mpeg:*,http-get:*:audio/flac:*');
  }

  @override
  Stream<OutputState> get states => _states.stream;
  @override
  OutputState get state => _states.value;

  /// Whether the renderer keeps playing the queue without the phone.
  bool get holdsQueue => renderer.holdsQueue;

  /// How many tracks the renderer has been given beyond the current one:
  /// all of them when it holds the queue, one with SetNext, else none.
  int get tracksAhead => switch (_session) {
        null => 0,
        AvTransportQueue q => q.supportsSetNext ? 1 : 0,
        final q => q.queue.length,
      };

  QueueRepeat _repeat = QueueRepeat.off;

  WiiMHandoff? _pendingHandoff;
  WiiMHandoff? get pendingHandoff => _pendingHandoff;

  void Function(List<QueueEntry>, int)? onOrderChanged;

  bool get nativeShuffle => _session is RendererHeldQueue && (_session as RendererHeldQueue).supportsShuffle;

  /// Confirms this WiiM is responding without attaching to its current input.
  Future<void> probe() async {
    await renderer.transport!.transportState();
  }

  /// Probe before deciding whether to randomise an album on the phone.
  Future<bool> prepareNativeShuffle() async {
    if (renderer.strategy != QueueStrategy.wiim) return false;
    await _ensureSession();
    return nativeShuffle;
  }

  Future<void> setNativeShuffle(bool on) => (_session as RendererHeldQueue).setShuffle(on);

  Future<RendererQueue> _ensureSession() async {
    if (_session != null) return _session!;
    final s = await renderer.createQueue();
    await _applyRepeat(s);
    if (s is RendererHeldQueue && s.nativeShuffle) {
      s.onOrderChanged = (entries, index) {
        if (identical(_session, s)) onOrderChanged?.call(entries, index);
      };
    }
    _sub = s.status.listen(_onStatus);
    _tick = Timer.periodic(const Duration(milliseconds: 250), (_) => _extrapolate());
    return _session = s;
  }

  void _onStatus(RendererStatus s) {
    connectionLost.value = s.connectionLost;
    if (s.connectionLost) return;
    _statusAt = DateTime.now();
    final queueLength = _session?.queue.length ?? 0;
    _states.add(OutputState(
      playing: s.state == TransportState.playing,
      buffering: s.state == TransportState.transitioning,
      completed: s.state == TransportState.stopped && s.index == queueLength - 1,
      index: s.detached ? -1 : s.index,
      position: s.position,
      duration: s.duration,
      error: s.detached ? 'Another app is controlling ${renderer.name}' : null,
    ));
  }

  void _extrapolate() {
    final s = _states.value;
    if (!s.playing) return;
    final elapsed = DateTime.now().difference(_statusAt);
    if (elapsed > const Duration(seconds: 3)) return; // stale; wait for poll
    final p = _session!.current.position + elapsed;
    final capped = s.duration != null && p > s.duration! ? s.duration! : p;
    _states.add(OutputState(
      playing: s.playing,
      buffering: s.buffering,
      index: s.index,
      position: capped,
      duration: s.duration,
      error: s.error,
    ));
  }

  @override
  Future<void> load(List<QueueEntry> entries, int index,
      {Duration position = Duration.zero, bool play = true, bool shuffle = false, Duration Function()? handoffPosition}) async {
    _pendingHandoff = null;
    final s = await _ensureSession();
    try {
      if (s is RendererHeldQueue) {
        await s.playQueue(entries, startIndex: index, shuffle: s.nativeShuffle ? shuffle : null,
            onPlayRequested: handoffPosition == null ? null : (handoff) {
              handoffPosition();
              _pendingHandoff = handoff;
            });
      } else {
        await s.playQueue(entries, startIndex: index);
      }
    } on UpnpActionException catch (error) {
      if (error.action == 'PlayQueueWithIndex' && error.code != null) _pendingHandoff = null;
      rethrow;
    }
    if (position > Duration.zero || handoffPosition != null) {
      await _seekOncePlaying(s, entries[index], position, handoffPosition);
    }
    if (!play) await s.pause();
  }

  /// Renderers such as the CXNv2 refuse Seek until the track has started,
  /// so a queue moved over mid-track would start from the beginning.
  Future<void> _seekOncePlaying(RendererQueue s, QueueEntry entry, Duration position, Duration Function()? handoffPosition) async {
    bool playing(RendererStatus status) => handoffPosition == null
        ? status.state == TransportState.playing
        : s is RendererHeldQueue && s.isPlaying(entry);
    try {
      if (!playing(s.current)) {
        await s.status.firstWhere(playing).timeout(const Duration(seconds: 10));
      }
      final target = handoffPosition?.call() ?? position;
      if (target > Duration.zero) await s.seek(target);
    } on TimeoutException {
      if (handoffPosition != null) rethrow;
    } on StateError {
      if (handoffPosition != null) rethrow;
    } on UpnpActionException catch (error) {
      if (handoffPosition != null) {
        final handoff = _pendingHandoff;
        if (handoff != null && error.code != null) {
          await stopHandoff(handoff);
          _pendingHandoff = null;
        }
        rethrow;
      }
    }
  }

  @override
  Future<List<QueueEntry>?> attach(List<QueueEntry> saved, {bool shuffle = false, bool? includeStopped}) =>
      _attach(saved, shuffle: shuffle, includeStopped: includeStopped);

  /// Confirms a possibly accepted Play using only the live native queue and transport.
  Future<List<QueueEntry>?> confirmHandoff(WiiMHandoff handoff, {bool shuffle = false}) {
    if (renderer.strategy != QueueStrategy.wiim) return Future.value(null);
    return _attach(const [], shuffle: shuffle, handoff: handoff);
  }

  Future<List<QueueEntry>?> _attach(List<QueueEntry> saved,
      {required bool shuffle, bool? includeStopped, WiiMHandoff? handoff}) async {
    final nativeProbe = includeStopped != null || renderer.strategy == QueueStrategy.wiim;
    final s = await _ensureSession();
    // A selection probe must not adopt a plain AVTransport fallback:
    // attaching to that strategy can write its next track.
    if (nativeProbe && (s is! RendererHeldQueue || renderer.strategy != QueueStrategy.wiim)) {
      return null;
    }
    final attached = s is RendererHeldQueue
        ? await s.attach(saved, shuffle: shuffle, includeStopped: includeStopped, handoff: handoff)
        : await s.attach(saved);
    if (!attached) return null;
    _onStatus(s.current);
    return s.queue;
  }

  @override
  Future<void> insert(int at, List<QueueEntry> entries) async => _session?.insert(at, entries);
  @override
  Future<void> removeAt(int at) async => _session?.removeAt(at);
  @override
  Future<void> move(int from, int to) async => _session?.move(from, to);

  @override
  Future<void> reorder(List<QueueEntry> from, List<QueueEntry> to) async {
    final s = _session;
    if (s == null || s.index < 0 || s.index >= s.queue.length) return;
    final current = s.queue[s.index];
    var at = to.indexWhere((e) => identical(e, current));
    if (at < 0) at = s.index < from.length ? to.indexWhere((e) => identical(e, from[s.index])) : -1;
    if (at < 0) return;
    await s.reorder(to, at);
    // Show the move now rather than at the next poll.
    _onStatus(s.current);
  }

  @override
  Future<void> setRepeat(QueueRepeat mode) async {
    _repeat = mode;
    if (_session case final s?) await _applyRepeat(s);
  }

  Future<void> _applyRepeat(RendererQueue s) async {
    try {
      await s.setRepeat(_repeat);
    } on Object {
      // Unreachable for now; the queue's own fallback still applies.
    }
  }

  @override
  Future<void> play() async => (await _ensureSession()).play();
  @override
  Future<void> pause() async => _session?.pause();
  @override
  Future<void> stop() async => _session?.stop();
  @override
  Future<void> clear() async {
    final s = _session;
    _session = null;
    _tick?.cancel();
    _tick = null;
    await _sub?.cancel();
    _sub = null;
    try {
      await s?.stop();
    } finally {
      await s?.dispose();
      _states.add(OutputState.idle);
    }
  }
  @override
  Future<void> seek(Duration position) async => _session?.seek(position);
  @override
  Future<void> skipTo(int index) async => _session?.skipTo(index);

  /// The renderer's volume, 0 to 100; null until read, or if it has no
  /// volume control. The Now Playing slider and, on Android, the side
  /// buttons both change it. Not disposed with the output: listeners may
  /// still be detaching.
  final volume = ValueNotifier<int?>(null);
  int? _volumeToSend;
  bool _sendingVolume = false;

  Future<void> readVolume() async {
    try {
      final v = await renderer.volume();
      // A change being sent is newer than what the renderer reports.
      if (v != null && !_sendingVolume) volume.value = v.clamp(0, 100);
    } on Object {
      // No volume control; the slider stays hidden.
    }
  }

  /// Sets the volume. While one request is out, newer values replace each
  /// other, so a quick run of changes sends only the last.
  void setVolume(int v) {
    v = v.clamp(0, 100);
    if (v == volume.value) return;
    volume.value = v;
    _volumeToSend = v;
    if (!_sendingVolume) unawaited(_sendVolume());
  }

  Future<void> _sendVolume() async {
    _sendingVolume = true;
    try {
      while (_volumeToSend != null) {
        final v = _volumeToSend!;
        _volumeToSend = null;
        try {
          await renderer.setVolume(v);
        } on Object {
          // Unreachable for now; the next change tries again.
        }
      }
    } finally {
      _sendingVolume = false;
    }
  }

  /// One press of a volume button: a sixteenth of the slider, as for the
  /// phone's own volume, so steps follow the slider's curve.
  void stepVolume(int direction) {
    final v = volume.value;
    if (v == null) return;
    var next = sliderToVolume((volumeToSlider(v) + direction / 16).clamp(0, 1));
    // Near zero the curve is flat; still move.
    if (next == v) next = v + direction.sign;
    setVolume(next);
  }

  /// Amplifiers are usually loud enough at 10 to 30, so the slider follows
  /// a curve: 20 sits near its middle-left instead of a fifth of the way
  /// along, giving the usual levels most of its length.
  static double volumeToSlider(int volume) => math.sqrt(volume.clamp(0, 100) / 100);
  static int sliderToVolume(double slider) => (slider * slider * 100).round();

  @override
  Future<void> dispose() async {
    _tick?.cancel();
    await _sub?.cancel();
    await _session?.dispose();
    connectionLost.dispose();
    await _states.close();
  }
}

extension RendererHandoffCleanup on RendererOutput {
  /// Stops an abandoned transfer only while its occurrence still owns playback.
  Future<void> stopHandoff(WiiMHandoff handoff, {bool Function()? allowed}) async {
    try {
      if (await confirmHandoff(handoff) != null && (allowed?.call() ?? true)) await stop();
    } on Object {
      // The device or source may have gone away during cleanup.
    }
  }
}
