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

  // WiiM starts the uploaded track at zero before it accepts Seek. Keep
  // the saved position visible until the renderer reports it back.
  ({QueueEntry entry, Duration position})? _resume;
  Timer? _resumeTimeout;

  void _cancelResume() {
    _resumeTimeout?.cancel();
    _resumeTimeout = null;
    _resume = null;
  }

  RendererOutput(this.renderer) {
    volumeOff.addListener(_volumeOffChanged);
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

  RendererHeldQueue? get _heldQueue => switch (_session) {
        RendererHeldQueue queue => queue,
        _ => null,
      };

  bool get importedQueue => _heldQueue?.importedQueue ?? false;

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

  bool get nativeShuffle => _heldQueue?.supportsShuffle ?? false;

  /// Confirms the renderer is responding without attaching to its current input.
  Future<void> probe() async {
    if (renderer.ohPlaylist case final playlist?) {
      await playlist.transportState();
    } else {
      await renderer.transport!.transportState();
    }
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
    final s = await renderer.createQueue(followExternalWiiM: false);
    // OpenHome writes SetRepeat immediately. Defer it until we load our
    // own queue so reconnecting cannot change another controller's mode.
    if (renderer.strategy != QueueStrategy.openHome) await _applyRepeat(s);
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
    if (s.connectionLost || s.detached || s.state == TransportState.stopped || s.state == TransportState.paused) {
      releaseVolume();
    } else if (s.playingVolume case final level?) {
      _playingVolume(level);
    }
    connectionLost.value = s.connectionLost;
    if (s.connectionLost) return;
    if (s.detached && renderer.strategy == QueueStrategy.wiim) {
      // Drop our observers without stopping the new controller's playback.
      final position = _resume?.position ?? s.position;
      unawaited(_releaseSession(stop: false));
      _states.add(OutputState(detachedIndex: s.index, position: position));
      return;
    }
    _statusAt = DateTime.now();
    final queue = _session?.queue ?? const <QueueEntry>[];
    if (_resume case final resume?) {
      if (s.index < 0 || !identical(queue.elementAtOrNull(s.index), resume.entry) ||
          s.position > resume.position || (s.state == TransportState.paused && s.position == resume.position)) {
        _cancelResume();
      }
    }
    _states.add(OutputState(
      playing: s.state == TransportState.playing,
      paused: s.state == TransportState.paused,
      buffering: s.state == TransportState.transitioning,
      completed: s.state == TransportState.stopped && s.index == queue.length - 1,
      index: s.detached ? -1 : s.index,
      position: _resume?.position ?? s.position,
      duration: s.duration,
      error: s.detached ? 'Another app is controlling ${renderer.name}' : null,
    ));
  }

  void _extrapolate() {
    final s = _states.value;
    if (!s.playing || _resume != null) return;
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
    if (renderer.strategy == QueueStrategy.openHome) await _applyRepeat(s);
    try {
      await _startAt(s, entries, index, position, () {
        if (s is! RendererHeldQueue) return s.playQueue(entries, startIndex: index);
        return s.playQueue(entries, startIndex: index, shuffle: s.nativeShuffle ? shuffle : null,
            onPlayRequested: handoffPosition == null ? null : (handoff) {
              handoffPosition();
              _pendingHandoff = handoff;
            });
      }, handoffPosition: handoffPosition, play: play);
    } on UpnpActionException catch (error) {
      if (error.action == 'PlayQueueWithIndex' && error.code != null) _pendingHandoff = null;
      rethrow;
    }
    if (!play) await s.pause();
  }

  /// Play the occurrence selected during pause without uploading the queue again.
  Future<void> playSelection(int index, Duration position) async {
    final s = _session;
    if (s == null) return;
    await _startAt(s, s.queue, index, position, () async {
      await s.skipTo(index);
      // AVTransport and PlayQueueWithIndex already start the requested track.
      if (s is RendererHeldQueue && renderer.strategy != QueueStrategy.wiim && identical(s, _session)) {
        await s.play();
      }
    });
  }

  Future<void> _startAt(RendererQueue s, List<QueueEntry> entries, int index, Duration position,
      Future<void> Function() start, {Duration Function()? handoffPosition, bool play = true}) async {
    _cancelResume();
    final entry = handoffPosition != null || position > Duration.zero ? entries[index] : null;
    final resume = _resume = handoffPosition == null && entry != null ? (entry: entry, position: position) : null;
    try {
      await _startPlayback(s, play && handoffPosition == null ? index : null, start, entries: entries);
      if (entry == null) return;
      if (resume != null && _resume != resume) return;
      await _seekOncePlaying(s, entry, position, handoffPosition);
    } finally {
      if (resume != null && _resume == resume && _resumeTimeout == null) _cancelResume();
    }
  }

  /// Renderers such as the CXNv2 refuse Seek until the track has started,
  /// so a queue moved over mid-track would start from the beginning.
  Future<void> _seekOncePlaying(RendererQueue s, QueueEntry entry, Duration position, Duration Function()? handoffPosition) async {
    final resume = _resume;
    bool playing(RendererStatus status) => handoffPosition != null || (s is RendererHeldQueue && s.externalInputActive != null)
        ? s is RendererHeldQueue && s.isPlaying(entry)
        : status.state == TransportState.playing;
    try {
      if (!playing(s.current)) {
        await s.status.firstWhere(playing).timeout(_startTimeout);
      }
      if (!identical(s, _session) || (resume != null && _resume != resume)) return;
      final target = handoffPosition?.call() ?? position;
      if (target > Duration.zero) await s.seek(target);
      if (resume != null && _resume == resume) {
        // Give a stale poll time to catch up, but let an ignored seek expire.
        _resumeTimeout = Timer(const Duration(seconds: 5), _cancelResume);
      }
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
    // A plain AVTransport fallback cannot confirm a native queue and
    // must not set the next track during a native selection probe.
    var attached = false;
    try {
      if (nativeProbe && (s is! RendererHeldQueue || renderer.strategy != QueueStrategy.wiim)) return null;
      attached = s is RendererHeldQueue
          ? await s.attach(saved, shuffle: shuffle, includeStopped: includeStopped, handoff: handoff)
          : await s.attach(saved);
      if (!attached) return null;
      _onStatus(s.current);
      return s.queue;
    } finally {
      if (!attached && nativeProbe && identical(_session, s)) await _releaseSession(stop: false);
    }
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
  Future<void> play() async {
    final s = await _ensureSession();
    await _startPlayback(s, s.index, s.play);
  }
  @override
  Future<void> pause() async {
    releaseVolume();
    final s = _session;
    if (s == null) return;
    await s.pause();
    // The status stream may deliver the acknowledgement after a skip.
    if (identical(s, _session) && s.current.state == TransportState.paused && !state.paused) {
      _onStatus(s.current);
    }
  }
  @override
  Future<void> stop() async {
    releaseVolume();
    _cancelResume();
    await _session?.stop();
  }
  @override
  Future<void> clear() async {
    try {
      await _releaseSession(stop: true);
    } finally {
      _states.add(OutputState.idle);
    }
  }

  Future<void> _releaseSession({required bool stop}) async {
    releaseVolume();
    final s = _session;
    _cancelResume();
    _session = null;
    _tick?.cancel();
    _tick = null;
    final sub = _sub;
    _sub = null;
    await sub?.cancel();
    try {
      if (stop) await s?.stop();
    } finally {
      await s?.dispose();
    }
  }
  @override
  Future<void> seek(Duration position) async {
    _cancelResume();
    await _session?.seek(position);
  }
  @override
  Future<void> skipTo(int index) async {
    _cancelResume();
    final s = _session;
    if (s != null) await _startPlayback(s, index, () => s.skipTo(index));
  }

  // Only an explicit start can arm a restore. Discovery, attachment and
  // passive status updates must never claim another player's volume.
  static const _startTimeout = Duration(seconds: 10);
  ({QueueEntry entry, DateTime until})? _volumeStart;
  bool _ownsVolume = false;
  int _volumeRequest = 0;

  late final bool _wiim = renderer.device.isWiiM;
  bool get followsVolume => !_wiim || (_ownsVolume && _heldQueue?.current.playingVolume != null &&
      !connectionLost.value && !_volumeOff);

  void releaseVolume() {
    if (_ownsVolume) _volumeToSend = null;
    _volumeRequest++;
    _volumeStart = null;
    _ownsVolume = false;
  }

  Future<void> _startPlayback(RendererQueue s, int? index, Future<void> Function() start, {List<QueueEntry>? entries}) async {
    if (s is! RendererHeldQueue || s.externalInputActive == null || !_wiim) return start();
    releaseVolume();
    if (index == null || index < 0 || _volumeOff) return start();
    final entry = (entries ?? s.queue).elementAtOrNull(index);
    final request = _volumeRequest;
    await start();
    if (entry != null && request == _volumeRequest && identical(_session, s) && !_volumeOff) {
      _volumeStart = (entry: entry, until: DateTime.now().add(_startTimeout));
    }
  }

  void _playingVolume(int level) {
    if (_volumeOff || volume.value == null || _sendingVolume || level < _range.min || level > _range.max) return;
    if (_volumeStart case final start?) {
      _volumeStart = null;
      if (DateTime.now().isAfter(start.until) || _heldQueue?.isPlaying(start.entry) != true) return;
      _ownsVolume = true;
    }
    // The speaker's level stays the speaker's: show it, never set it back.
    if (_ownsVolume) _showVolume(level);
  }

  /// Renderers whose volume control the user turned off, by UDN: their
  /// slider is hidden and the phone's buttons leave their volume alone.
  /// Loaded from and saved to preferences by the app.
  static final volumeOff = ValueNotifier<Set<String>>(const {});

  bool get _volumeOff => volumeOff.value.contains(id);

  void _volumeOffChanged() {
    if (_volumeOff) {
      releaseVolume();
      volume.value = null;
      _level = null;
    } else if (volume.value == null) {
      unawaited(readVolume());
    }
  }

  /// The renderer's volume as a share of its range, 0 to 100; null until
  /// read, or if it has no volume control, a fixed volume, or the user
  /// turned volume control off for it. The Now Playing slider and the
  /// phone's buttons both change it. Not disposed with the output:
  /// listeners may still be detaching.
  final volume = ValueNotifier<int?>(null);

  /// The same volume on the renderer's own scale, as its display shows it.
  int? get volumeLevel => _level;
  int? _level;

  /// Where the renderer applies no gain (0 dB), as a share of its range;
  /// only OpenHome renderers report it. At that level a renderer with
  /// digital volume passes the samples unchanged.
  int? get unity => _unity == null ? null : _percentOf(_unity!);
  int? _unity;

  /// Whether the volume sits at [unity].
  bool get atUnity => _unity != null && _level == _unity;
  VolumeRange _range = (min: 0, max: 100);
  // No declared range: the 0 to 100 is a guess, so the slider keeps a curve.
  bool _curved = true;
  int? _volumeToSend;
  // Counts changes made here, so a read that started before one doesn't
  // put the old level back.
  int _volumeChanges = 0;
  Timer? _volumePoll;
  int _volumeWatchers = 0;
  bool _sendingVolume = false;

  int _percentOf(int level) => _range.max == _range.min
      ? 0
      : ((level - _range.min) * 100 / (_range.max - _range.min)).round().clamp(0, 100);
  int _levelOf(int percent) =>
      (_range.min + percent * (_range.max - _range.min) / 100).round().clamp(_range.min, _range.max);

  /// Re-reads the volume every [every] while anyone watches, so changes
  /// made on the renderer itself (its knob or remote, another app) show
  /// up. Returns the function that stops watching.
  void Function() watchVolume({Duration every = const Duration(seconds: 2)}) {
    _volumeWatchers++;
    _volumePoll ??= Timer.periodic(every, (_) => unawaited(readVolume()));
    var stopped = false;
    return () {
      if (stopped) return;
      stopped = true;
      if (--_volumeWatchers == 0) {
        _volumePoll?.cancel();
        _volumePoll = null;
      }
    };
  }

  Future<void> readVolume() async {
    // While playing, use the level sampled with the track. A separate
    // rendering-control read could already belong to a different source.
    if (_volumeOff || _ownsVolume) return;
    final changes = _volumeChanges;
    try {
      final declared = await renderer.volumeRange();
      final range = declared ?? (min: 0, max: 100);
      _range = range;
      _curved = declared == null;
      _unity = renderer.volumeUnity;
      // A single-point range: the renderer's volume is fixed.
      if (range.min == range.max) {
        volume.value = null;
        return;
      }
      final v = await renderer.volume();
      // A change being sent is newer than what the renderer reports.
      if (v == null || _sendingVolume || _volumeOff || _ownsVolume || changes != _volumeChanges) return;
      _showVolume(v.clamp(range.min, range.max));
    } on Object {
      // No volume control; the slider stays hidden.
    }
  }

  void _showVolume(int level) {
    _level = level;
    volume.value = _percentOf(level);
  }

  /// Sets the volume, 0 to 100 of the renderer's range. While one request
  /// is out, newer values replace each other, so a quick run of changes
  /// sends only the last. Does nothing while the volume is unknown, fixed
  /// or turned off.
  void setVolume(int percent) {
    percent = percent.clamp(0, 100);
    _apply(percent, _levelOf(percent));
  }

  void _apply(int percent, int level) {
    if (volume.value == null || _volumeOff) return;
    _volumeRequest++;
    _volumeStart = null;
    _volumeChanges++;
    volume.value = percent;
    if (level == _level) return;
    _level = level;
    _volumeToSend = level;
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
  /// phone's own volume, and at least one level on a short scale.
  void stepVolume(int direction) {
    final v = volume.value;
    final current = _level;
    if (v == null || current == null) return;
    final next = fromSlider((toSlider(v) + direction / 16).clamp(0, 1));
    var level = _levelOf(next);
    if (level == current) level = (current + direction.sign).clamp(_range.min, _range.max);
    _apply(level == _levelOf(next) ? next : _percentOf(level), level);
  }

  /// Where [volume] (0 to 100) sits on the slider, and back. With a
  /// declared range the slider runs straight along the renderer's own
  /// scale, as its display and remote do: renderers shape that scale
  /// themselves (OpenHome steps are a fixed number of decibels; the CXNv2's
  /// 0 to 30 spans -97 to 0 dB). Without one, 0 to 100 is a guess and the
  /// renderer may only use the low part, so the slider keeps a curve that
  /// gives the low levels most of its length.
  double toSlider(int volume) {
    final x = volume.clamp(0, 100) / 100;
    return _curved ? math.sqrt(x) : x;
  }

  int fromSlider(double slider) => ((_curved ? slider * slider : slider) * 100).round();

  @override
  Future<void> dispose() async {
    volumeOff.removeListener(_volumeOffChanged);
    _volumePoll?.cancel();
    await _releaseSession(stop: false);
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
