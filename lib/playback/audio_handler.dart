import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import '../car/car_library.dart';
import '../car/car_services.dart';
import 'keep_alive.dart';
import 'local_output.dart';
import 'output.dart';
import 'relay.dart';
import 'renderer_output.dart';
import 'system_volume.dart';

/// The single place playback is controlled from: the app UI, the lock
/// screen and notification, headset buttons and (later) Android Auto and
/// CarPlay. It owns the queue and drives whichever [Output] is active.
class MinstrelAudioHandler extends BaseAudioHandler with SeekHandler {
  final LocalOutput localOutput;
  late Output _output = localOutput;

  /// Notifies when playback moves to a different output.
  late final ValueNotifier<Output> outputListenable = ValueNotifier(_output);

  /// The renderer a listener is waiting to select. Playback stays on [output].
  final pendingRenderer = ValueNotifier<MediaRenderer?>(null);
  _UnconfirmedHandoff? _unconfirmed;
  StreamSubscription<OutputState>? _sub;

  /// iOS only: keeps the lock screen controls and the app running while a
  /// renderer plays.
  late final KeepAlive? _keepAlive;
  bool _sessionReady = false;

  List<QueueEntry> _entries = const [];
  QualityPreference preference = QualityPreference.best;

  /// Items from the last request in no format the output can play.
  List<DidlItem> skipped = const [];

  /// Items from the last request that were left out because they live in a
  /// paired home and the output is a renderer, which can only fetch them if
  /// this phone passes them on — and that isn't allowed on this network.
  /// Asking [relay] and queueing again is what clears this.
  List<DidlItem> needRelay = const [];

  /// Set once the home proxy exists. Without it, or without the user's
  /// permission for the network the phone is on, home tracks can't go to a
  /// renderer at all.
  Relay? relay;

  /// A queue that's shown but not yet loaded into the output: restored
  /// after a restart, or kept when the renderer had moved on to something
  /// else. Play (or picking a track) loads it from here.
  int _pendingIndex = -1;
  Duration _pendingPosition = Duration.zero;

  // A paused renderer still owns its old track. Follow that occurrence
  // if its remote resumes it before the listener presses Play here.
  ({QueueEntry selected, QueueEntry paused, Duration position})? _pausedSelection;

  /// A relaunch follows the last output even when there is no saved queue.
  /// Unlike [pendingRenderer], this never requests a playback handoff.
  final restoringOutput = ValueNotifier<String?>(null);

  // A phone queue parked on this WiiM until Play, including across relaunch.
  String? _stagedFor;
  String? _lastPlayedOn;
  String? _deferredOutput;

  /// A frozen Minstrel checkpoint, not a remote control for another app.
  bool get lastPlayedOnRenderer => _lastPlayedOn == _output.id && hasPendingQueue;

  void _parkRenderer(int index, Duration position) {
    _pendingIndex = index;
    _pendingPosition = position;
    _lastPlayedOn = _stagedFor = _output.id;
  }

  // An explicit choice supersedes an in-flight read of the previous renderer.
  Object? _outputRequest;
  Object? _connecting;
  bool get connectingRenderer => _connecting != null;

  Object _beginOutputRequest() => _connecting = _outputRequest = Object();

  void _endOutputRequest(Object request) {
    if (_outputRequest == request) _outputRequest = null;
    if (_connecting == request) _connecting = null;
  }

  /// Receives the queue to save, a couple of seconds after it changes and
  /// periodically during playback.
  void Function(QueueSnapshot)? onSnapshot;

  /// Ends the app; set on Android. Called when Minstrel is swiped away from
  /// recent apps while nothing plays.
  Future<void> Function()? onExit;
  QueueSnapshot? _closingQueue;

  /// Receives tracks played from Minstrel's queue on any output for the offline cache.
  void Function(QueueEntry)? onPlayed;

  /// A copy held on this device, served to a renderer through the relay,
  /// for when the renderer cannot reach the server and neither can we.
  /// Null when there is none, or when the relay is not open.
  DidlResource? Function(DidlResource wanted, List<ProtocolInfo> sinks)? copyForRenderer;
  String? _noted;
  bool _followingRendererQueue = false;
  Timer? _saveTimer;
  DateTime _savedAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _savedIndex = -1;

  MinstrelAudioHandler({LocalOutput? localOutput, KeepAlive? keepAlive})
      : localOutput = localOutput ?? LocalOutput() {
    _keepAlive = keepAlive ?? (Platform.isIOS ? KeepAlive(_canRecoverSession) : null);
    _listen();
  }

  bool _canRecoverSession() {
    final out = _output;
    return out is RendererOutput && !_carConnected && !out.connectionLost.value &&
        _loaded && out.state.playing && out.state.error == null;
  }

  /// iOS can miss artwork published before the audio session became active.
  /// Offer the current cover again on lock/unlock, without reloading the queue.
  void refreshNowPlaying() {
    if (_keepAlive == null || _carConnected || !_loaded) return;
    if (_output case RendererOutput out) {
      if (out.connectionLost.value || !_keepAlive.playing) return;
    }
    final item = mediaItem.value;
    if (item?.artUri != null) mediaItem.add(item);
  }

  QueueRepeat _repeat = QueueRepeat.off;
  bool _shuffled = false;

  /// While shuffled, the queue in the order to go back to. Kept in step
  /// with the queue: tracks added go in here too, removed ones drop out.
  List<QueueEntry> _unshuffled = const [];

  /// Whether shuffle and repeat are offered at all (a setting). When they
  /// aren't, both stay off and no buttons for them are shown anywhere.
  bool _modesOffered = false;
  final _random = math.Random();

  /// Receives the modes whenever they change, to remember them.
  void Function(QueueRepeat repeat, bool shuffled)? onModes;

  QueueRepeat get repeat => _repeat;
  bool get shuffled => _shuffled;
  bool get modesOffered => _modesOffered;

  /// Offers shuffle and repeat, or withdraws them and turns both off.
  Future<void> offerModes(bool on) async {
    _modesOffered = on;
    if (!on) {
      await setShuffleMode(AudioServiceShuffleMode.none);
      await setRepeatMode(AudioServiceRepeatMode.none);
    }
    _publish(_output.state);
  }

  /// The modes from the last run, set before the queue is restored.
  void restoreModes(QueueRepeat repeat, bool shuffled) {
    if (!_modesOffered) return;
    _repeat = repeat;
    _shuffled = shuffled;
    unawaited(_output.setRepeat(repeat).catchError((Object _) {}));
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    final mode = switch (repeatMode) {
      AudioServiceRepeatMode.none => QueueRepeat.off,
      AudioServiceRepeatMode.one => QueueRepeat.one,
      _ => QueueRepeat.all,
    };
    if (mode == _repeat || (mode != QueueRepeat.off && !_modesOffered)) return;
    _repeat = mode;
    onModes?.call(_repeat, _shuffled);
    _publish(_output.state);
    await _output.setRepeat(mode);
  }

  /// Off, all, one, as the player's repeat button goes round.
  Future<void> cycleRepeat() => setRepeatMode(switch (_repeat) {
        QueueRepeat.off => AudioServiceRepeatMode.all,
        QueueRepeat.all => AudioServiceRepeatMode.one,
        QueueRepeat.one => AudioServiceRepeatMode.none,
      });

  /// Shuffling puts the queue itself in a random order, the current track
  /// first, so that what the queue shows is what plays, on this phone and
  /// on players that hold the queue themselves alike. Turning it off puts
  /// back the order from before and carries on from the current track.
  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    final on = shuffleMode != AudioServiceShuffleMode.none;
    if (on == _shuffled || (on && !_modesOffered)) return;
    final out = _output;
    if (on) _unshuffled = List.of(_entries);
    final native = _loaded && out is RendererOutput && out.nativeShuffle;
    if (native) {
      await out.setNativeShuffle(on);
      if (!identical(out, _output)) return;
    }
    _shuffled = on;
    onModes?.call(_repeat, on);
    if (native) {
      if (!on) _unshuffled = const [];
      _publish(out.state);
      _saveSoon();
      return;
    }
    final current = _currentEntry;
    final List<QueueEntry> order;
    if (on) {
      order = _shuffledAround(current, _entries);
    } else {
      order = matchOrder(_unshuffled, _entries);
      _unshuffled = const [];
    }
    await _reorder(order, current);
  }

  Future<void> toggleShuffle() =>
      setShuffleMode(_shuffled ? AudioServiceShuffleMode.none : AudioServiceShuffleMode.all);

  @override
  Future<dynamic> customAction(String name, [Map<String, dynamic>? extras]) async {
    switch (name) {
      case _repeatAction:
        await cycleRepeat();
      case _shuffleAction:
        await toggleShuffle();
      case _closeAction:
        await stopAndExit();
    }
    return null;
  }

  static const _repeatAction = 'repeat';
  static const _shuffleAction = 'shuffle';
  static const _closeAction = 'close';

  bool _carConnected = false;

  /// Android Auto is connected. The car gets the same buttons as the lock
  /// screen, and quitting from there while driving would be a hazard, so
  /// the close button goes while it is.
  set carConnected(bool connected) {
    if (connected == _carConnected) return;
    _carConnected = connected;
    _publish(_output.state);
  }

  /// The lock screen's close button: stops the music, on the phone or a
  /// network player, and exits.
  Future<void> stopAndExit() async {
    final exit = onExit;
    if (exit == null) return;
    // Stop can reset the WiiM clock before Android writes the exit snapshot.
    if (_isWiiM(_output)) _closingQueue = snapshot();
    try {
      if (!lastPlayedOnRenderer) {
        await _output.stop().timeout(const Duration(seconds: 3), onTimeout: () {}).catchError((Object _) {});
      }
      await exit();
    } finally {
      _closingQueue = null;
    }
  }

  QueueEntry? get _currentEntry {
    final i = _currentIndex;
    return i >= 0 && i < _entries.length ? _entries[i] : null;
  }

  /// [entries] in a random order, [first] (when there is one) leading.
  List<QueueEntry> _shuffledAround(QueueEntry? first, List<QueueEntry> entries) {
    final rest = [
      for (final e in entries)
        if (!identical(e, first)) e,
    ]..shuffle(_random);
    return [?first, ...rest];
  }

  /// Shown instead of the output's own index while it catches up with a
  /// new order.
  int? _shownIndex;
  bool _reordering = false;

  /// Puts the queue in [order] (the same entries), [current] playing on.
  Future<void> _reorder(List<QueueEntry> order, QueueEntry? current) async {
    final from = _entries;
    final index = current == null ? -1 : order.indexWhere((e) => identical(e, current));
    _reordering = true;
    _shownIndex = index >= 0 ? index : null;
    try {
      _setEntries(order);
      if (_loaded) {
        await _output.reorder(from, order);
      } else if (index >= 0) {
        _pendingIndex = index;
      }
    } finally {
      _shownIndex = null;
      _reordering = false;
    }
    _publish(_output.state);
  }

  /// Where the output was at the last state, to notice it going round.
  int _lastIndex = -1;

  /// Shuffled and repeating: each time round gets a new order.
  void _reshuffleIfRoundAgain(int index) {
    final last = _lastIndex;
    _lastIndex = index;
    if (!_shuffled || _repeat != QueueRepeat.all || _reordering || _entries.length < 3) return;
    if (last != _entries.length - 1 || index != 0) return;
    if (_output case RendererOutput(nativeShuffle: true)) return;
    final current = _entries[0];
    unawaited(_reorder(_shuffledAround(current, _entries), current));
  }

  /// The car's menus. Android Auto may connect while the app is still
  /// starting, so its requests wait for this.
  final _car = Completer<CarLibrary>();

  void attachCar(CarLibrary car) {
    _car.complete(car);
    car.changed.listen((id) => _carChanges[id == CarLibrary.top ? AudioService.browsableRootId : id]?.add(const {}));
  }

  final _carChanges = <String, BehaviorSubject<Map<String, dynamic>>>{};

  /// Tells Android Auto to ask again when a list it shows has changed, such
  /// as servers found after the car started the app.
  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) =>
      _carChanges.putIfAbsent(parentMediaId, BehaviorSubject.new);

  static const _resumeId = 'resume';

  @override
  Future<List<MediaItem>> getChildren(String parentMediaId, [Map<String, dynamic>? options]) async {
    final car = await _car.future;
    try {
      if (parentMediaId == AudioService.browsableRootId) {
        _republish();
        return car.roots().map(carMediaItem).toList();
      }
      if (parentMediaId == AudioService.recentRootId) {
        // Android's "resume playback" suggestion: the current track.
        final item = mediaItem.value;
        return item == null ? const [] : [item.copyWith(id: _resumeId, playable: true, artUri: carArt(item.artUri))];
      }
      final page = options?['android.media.browse.extra.PAGE'] as int?;
      final size = options?['android.media.browse.extra.PAGE_SIZE'] as int?;
      return (await car.children(parentMediaId, page: page, pageSize: size)).map(carMediaItem).toList();
    } on Object catch (e) {
      debugPrint('car: browsing $parentMediaId failed: $e');
      return const [];
    }
  }

  /// Sends the queue, track and state to the media session again. Android
  /// may have recreated the playback service since they last changed, and a
  /// new session starts out empty: the car would show nothing playing. The
  /// car asks for the top of its menus whenever it connects.
  void _republish() {
    queue.add(queue.value);
    if (mediaItem.value case final item?) mediaItem.add(item);
    _publish(_output.state);
  }

  @override
  Future<List<MediaItem>> search(String query, [Map<String, dynamic>? extras]) async =>
      (await (await _car.future).search(query)).map(carMediaItem).toList();

  @override
  Future<void> playFromMediaId(String mediaId, [Map<String, dynamic>? extras]) async {
    final car = await _car.future;
    if (mediaId == _resumeId) {
      await car.player.resume();
    } else {
      await car.play(mediaId);
    }
  }

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) async =>
      (await _car.future).playFromSearch(query);

  Output get output => _output;
  List<QueueEntry> get entries => _entries;
  OutputState get outputState => _output.state;
  Stream<OutputState> get outputStates => _output.states;

  static bool _isWiiM(Output out) => out is RendererOutput && out.renderer.strategy == QueueStrategy.wiim;
  bool get _loaded => _output.state.index >= 0;
  bool get localPlaybackActive => _output.isLocal && (_output.state.playing || _output.state.buffering);
  int get _currentIndex {
    if (_pausedSelection case final choice?) return _entries.indexOf(choice.selected);
    return _loaded ? _output.state.index : _pendingIndex;
  }
  Duration get _currentPosition => _loaded && _pausedSelection == null ? _output.state.position : _pendingPosition;
  String? get restoredOutputId => restoringOutput.value;

  // On startup LAN discovery may still be pending when the app is hidden.
  String get _snapshotOutput => restoredOutputId ?? (_loaded ? null : _deferredOutput ?? _lastPlayedOn) ?? _output.id;

  QueueSnapshot snapshot() => _closingQueue ?? QueueSnapshot(
        outputId: _snapshotOutput,
        awaitingPlay: _pausedSelection != null || (_entries.isNotEmpty && _stagedFor == _snapshotOutput),
        followingRendererQueue: _followingRendererQueue,
        lastPlayedOnRenderer: _lastPlayedOn == _snapshotOutput && _lastPlayedOn == _stagedFor,
        entries: _entries,
        index: _currentIndex,
        position: _currentPosition,
        unshuffled: _shuffled ? _unshuffledPositions() : null,
      );

  List<int> _unshuffledPositions() {
    final at = Map<QueueEntry, int>.identity();
    for (var i = 0; i < _entries.length; i++) {
      at[_entries[i]] = i;
    }
    return [
      for (final e in _unshuffled) ?at[e],
    ];
  }

  /// Saves now; for when the app is about to be suspended or killed.
  void saveNow() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _savedAt = DateTime.now();
    _savedIndex = _currentIndex;
    onSnapshot?.call(snapshot());
  }

  void _saveSoon() {
    // Position ticks arrive several times a second. Keep the first deadline
    // and capture the latest index and position when it fires.
    _saveTimer ??= Timer(const Duration(seconds: 2), saveNow);
  }

  /// After a drive the phone may still have the car queue loaded. Keep its
  /// place for Play on the home output without starting a handoff.
  void restoreOutput(String? id) {
    restoringOutput.value = id == localOutput.id || id == '' ? null : id;
    if (_output.isLocal && _loaded) _stagedFor = restoringOutput.value;
  }

  /// Shows a saved queue without playing it. Older versions only recorded
  /// the output in the queue, which can lag behind a more recent choice.
  void restore(QueueSnapshot? snap, {String? outputId, bool deferOutput = false}) {
    final id = outputId ?? snap?.outputId;
    // On mobile the home player must wait for LAN discovery. Keep the
    // parked queue's destination even when it is not safe to connect yet.
    restoreOutput(deferOutput ? null : id);
    if (snap == null || snap.entries.isEmpty) return;
    if (_shuffled) {
      _unshuffled = snap.unshuffled == null
          ? List.of(snap.entries)
          : [for (final i in snap.unshuffled!) snap.entries[i]];
    }
    _followingRendererQueue = snap.followingRendererQueue;
    _setEntries(snap.entries);
    // Saving before mobile discovery finishes must not turn a WiiM
    // session into a phone queue waiting for an explicit handoff.
    _deferredOutput = deferOutput && snap.outputId != localOutput.id ? snap.outputId : null;
    _pendingIndex = snap.index;
    _pendingPosition = snap.position;
    // A drive can end with the app suspended. A phone queue saved while
    // keeping a separate home choice should still wait for Play there.
    final fromPhone = snap.outputId == localOutput.id && id != localOutput.id;
    _stagedFor = fromPhone || (snap.awaitingPlay && snap.outputId == id) ? id : null;
    _lastPlayedOn = snap.lastPlayedOnRenderer && snap.outputId == _stagedFor ? _stagedFor : null;
    _publish(_output.state);
  }

  /// Goes back to this device when the renderer in use has gone, e.g. the
  /// phone left the home network. The queue stays where the renderer last
  /// was, paused: nothing starts playing on the phone by itself.
  Future<void> dropOutput() async {
    final request = _beginOutputRequest();
    _endSelection();
    restoringOutput.value = null;
    try {
      if (_output.isLocal) {
        _saveSoon();
        return;
      }
      final sinks = await localOutput.sinks();
      if (_outputRequest != request) return;
      final position = _currentPosition;
      final r = _resolve([for (final e in _entries) e.item], _currentIndex, sinks, local: true);
      _leftOutSwitch = null;
      await _carryOver(localOutput, r, position, false);
    } finally {
      _endOutputRequest(request);
    }
  }

  /// Reconnects to the saved or selected renderer at its rediscovered
  /// address. Keep the current output until the new session answers.
  Future<bool> adopt(Output out, {bool userSelected = false}) async {
    final previous = _output;
    final pending = pendingRenderer.value;
    if ((!userSelected && connectingRenderer) || (pending == null && localPlaybackActive) ||
        (pending?.udn ?? restoredOutputId ?? previous.id) != out.id ||
        (pending != null && out is! RendererOutput) ||
        identical(out, previous)) {
      if (!identical(out, previous)) _release(out);
      return false;
    }
    Object? request;
    try {
      if (pending != null && out.id != previous.id && out.id != restoredOutputId) {
        final handoff = _unconfirmed;
        if (handoff == null) return await _switchTo(out);
        request = _beginOutputRequest();
        return await _confirmHandoff(out as RendererOutput, handoff, request);
      }
      request = _beginOutputRequest();
      final native = _isWiiM(previous);
      final before = _entries;
      final selecting = userSelected || pending != null;
      final wiim = _isWiiM(out);
      // Earlier releases saved lists imported from WiiM Home as well.
      final external = wiim && _followingRendererQueue;
      final staged = _entries.isNotEmpty && _stagedFor == out.id;
      final attached = await _prepareOutput(out, follow: !native, userSelected: selecting,
          probeOnly: staged || external);
      if (_outputRequest != request || (previous.isLocal && restoredOutputId != out.id)) return false;
      if (!identical(before, _entries)) return false;
      if (selecting && _deferSwitch(out)) return false;
      if (native && !selecting && !_isWiiM(out)) {
        throw StateError('The native queue on ${previous.name} is unavailable.');
      }
      final position = _currentPosition;
      final index = _currentIndex;
      if (previous.isLocal && _loaded) {
        if (localPlaybackActive) return false;
        await previous.clear();
        if (_outputRequest != request || !identical(before, _entries)) return false;
      }
      _leftOutSwitch = null;
      skipped = needRelay = const [];
      _showQueue(out, external ? const [] : _entries, external ? -1 : index, position, attached: attached,
          park: wiim && attached == null && !external && !staged && index >= 0);
      // On foreground re-entry, wait for the speaker to confirm our queue
      // before repairing an interrupted lock screen session.
      if (_keepAlive != null && attached != null && previous.id == out.id && _canRecoverSession()) {
        unawaited(_keepAlive.recover());
      }
      return true;
    } catch (error) {
      if (userSelected || (error is! Exception && error is! StateError)) rethrow;
      debugPrint('Reconnecting to ${out.id} failed: $error');
      return false;
    } finally {
      if (request != null) {
        _endOutputRequest(request);
        if (!identical(out, _output)) _release(out);
      }
    }
  }

  Future<List<QueueEntry>?> _prepareOutput(Output out, {required bool follow, required bool userSelected,
      required bool probeOnly}) async {
    if (out is! RendererOutput) return follow ? await out.attach(_entries) : null;
    // On a fresh session this only remembers the mode. Setting it after
    // attachment would send a command to a queue we are just observing.
    await out.setRepeat(_repeat);
    final wiim = out.renderer.strategy == QueueStrategy.wiim;
    try {
      if (probeOnly || (wiim ? _entries.isEmpty : !follow)) {
        await out.probe();
        return null;
      }
      final reconnecting = _output.id == out.id && _loaded;
      // On relaunch a stopped WiiM can still list our tracks at 0:00.
      // Keep the saved position until Play. A live reconnection can follow a stop.
      return await out.attach(_entries, shuffle: _shuffled, includeStopped: wiim ? reconnecting : null);
    } on Exception catch (error) {
      // An input may answer without readable queue metadata. A missing
      // network response instead needs a retry on the selected renderer.
      // A read failure is not evidence that a different app owns the queue.
      if (wiim && !userSelected && !probeOnly && _entries.isNotEmpty) rethrow;
      if (isRendererConnectionError(error)) {
        if (!userSelected) rethrow;
        out.connectionLost.value = true;
      } else if (!wiim || (error is! UpnpActionException && error is! FormatException)) {
        rethrow;
      }
      debugPrint('Could not read the queue on ${out.name}: $error');
      return null;
    }
  }

  Future<void> _loadOutput(Output out, List<QueueEntry> entries, int index,
      {Duration position = Duration.zero, bool fresh = false, Duration Function()? handoffPosition}) async {
    if (identical(out, _output)) _followingRendererQueue = false;
    if (out is! RendererOutput) return out.load(entries, index, position: position);
    final nativeShuffle = _shuffled && (fresh ? out.nativeShuffle : await out.prepareNativeShuffle());
    // A transferred queue may already be shuffled. Upload its original
    // order so the device can undo shuffle without a second load.
    final order = nativeShuffle && !fresh ? matchOrder(_unshuffled, entries) : entries;
    await out.load(order, identical(order, entries) ? index : order.indexOf(entries[index]),
        position: handoffPosition?.call() ?? position, shuffle: nativeShuffle, handoffPosition: handoffPosition);
  }

  Future<void> _loadPending([int? index]) async {
    _outputRequest = null;
    restoringOutput.value = null;
    final out = _output;
    final entries = _entries;
    final at = (index ?? _pendingIndex).clamp(0, entries.length - 1);
    // Keep the saved progress on screen until Play. Seeking back to the
    // end after waking the WiiM would immediately stop the new playback.
    final finished = lastPlayedOnRenderer && atUpnpTrackEnd(_pendingPosition, queue.value[at].duration);
    await _loadOutput(out, entries, at, position: index == null && !finished ? _pendingPosition : Duration.zero);
    if (identical(out, _output) && (identical(entries, _entries) || _loaded)) {
      // The speaker may have stayed on the other input during the seek.
      if (out.state.detachedIndex != null) return;
      _stagedFor = null;
      _pendingIndex = -1;
      if (_lastPlayedOn != null && _loaded) _publish(out.state);
    }
  }

  /// Plays [items] starting at [start], choosing for each the resource the
  /// current output can play. Items with none are left out of the queue.
  Future<void> playItems(List<DidlItem> items, int start) async {
    _outputRequest = null;
    restoringOutput.value = null;
    _stagedFor = null;
    var r = _resolve(items, start, await _output.sinks(), local: _output.isLocal);
    if (_shuffled) {
      // Shuffled: the track asked for first, then the rest at random.
      _unshuffled = r.entries;
      final out = _output;
      if (r.entries.isNotEmpty && !(out is RendererOutput && await out.prepareNativeShuffle())) {
        r = _Resolved(_shuffledAround(r.entries[r.index], r.entries), 0, r.unplayable, r.needRelay);
      }
    }
    skipped = r.unplayable;
    needRelay = r.needRelay;
    // Set before the queue goes out, so the state published with it already
    // names the track we are about to start on. A queue that arrives with
    // the previous index -- null on a fresh start -- leaves a car showing it
    // parked on the first track, and a head unit that only re-reads its
    // position when the queue changes never catches up, however correct the
    // index we send afterwards.
    _pendingIndex = r.entries.isEmpty ? -1 : r.index;
    _setEntries(r.entries);
    // Queue and position belong together: published apart, the car shows the
    // new queue against the old index.
    _publish(_output.state, at: _pendingIndex);
    if (r.entries.isEmpty) {
      await _output.stop();
      return;
    }
    await _loadOutput(_output, r.entries, r.index, fresh: true);
  }

  /// Inserts [items] right after the current track. Returns how many were
  /// added; the rest are in [skipped].
  Future<int> playNext(List<DidlItem> items) => _insertItems(_currentIndex + 1, items);

  /// Appends [items] to the queue.
  Future<int> addToQueue(List<DidlItem> items) => _insertItems(_entries.length, items);

  Future<int> _insertItems(int at, List<DidlItem> items) async {
    // Nothing queued yet: adding is the same as playing.
    if (_entries.isEmpty) {
      await playItems(items, 0);
      return _entries.length;
    }
    final r = _resolve(items, 0, await _output.sinks(), local: _output.isLocal);
    skipped = r.unplayable;
    needRelay = r.needRelay;
    if (r.entries.isEmpty) return 0;
    at = at.clamp(0, _entries.length);
    if (_shuffled) {
      // In the order to go back to: after the track they follow here, or
      // at the end when added to the end.
      final u = List.of(_unshuffled);
      var pos = u.length;
      if (at == 0) {
        pos = 0;
      } else if (at < _entries.length) {
        final k = u.indexWhere((e) => identical(e, _entries[at - 1]));
        if (k >= 0) pos = k + 1;
      }
      _unshuffled = u..insertAll(pos, r.entries);
    }
    _setEntries([..._entries]..insertAll(at, r.entries), keepPending: true);
    if (_loaded) await _output.insert(at, r.entries);
    return r.entries.length;
  }

  @override
  Future<void> removeQueueItemAt(int index) async {
    if (index < 0 || index >= _entries.length) return;
    _setEntries([..._entries]..removeAt(index), keepPending: true);
    if (_loaded) await _output.removeAt(index);
    if (_entries.isEmpty) await clearQueue();
  }

  /// Drops queued tracks that [reachable] says cannot be got at from here:
  /// their server is out of reach and no copy is held on this device.
  ///
  /// The one playing is left where it is whatever its state. Taking the rug
  /// from under playback would be worse than letting a track fail on its
  /// own, and it is the one the listener can see.
  Future<int> pruneQueue(bool Function(QueueEntry) reachable) async {
    // Never while an output holds the queue -- playing, paused or buffering.
    // Tidying a stale queue is worth doing; doing it under a listener is
    // not, and driving away from home turns every LAN address unreachable
    // at the moment they least want the queue touched. Dead entries then
    // last until the queue is next restored, which is when this is useful
    // anyway: reopening the app somewhere else.
    // A parked WiiM queue belongs to the home network. Losing sight of
    // its server from the phone must not delete the rest of the album.
    if (_loaded || _isWiiM(_output) || _snapshotOutput != _output.id) return 0;
    // Keep the occurrence by identity as preceding rows are removed.
    final playing = _currentEntry;
    var dropped = 0;
    for (var i = _entries.length - 1; i >= 0; i--) {
      if (identical(_entries[i], playing) || reachable(_entries[i])) continue;
      await removeQueueItemAt(i);
      dropped++;
    }
    return dropped;
  }

  /// Moves a queued track; the one playing stays put.
  Future<void> moveQueueItem(int from, int to) async {
    if (from == _currentIndex || from == _output.state.index || from < 0 || from >= _entries.length) return;
    to = to.clamp(0, _entries.length - 1);
    final list = [..._entries];
    list.insert(to, list.removeAt(from));
    _setEntries(list, keepPending: true);
    if (_loaded) await _output.move(from, to);
  }

  Future<void> clearQueue() async {
    _pendingIndex = -1;
    _followingRendererQueue = false;
    _stagedFor = null;
    _lastPlayedOn = null;
    _setEntries(const []);
    await _output.clear();
    mediaItem.add(null);
    await super.stop();
  }

  /// Picks a resource for each item, and for a renderer a URL it can
  /// actually fetch.
  _Resolved _resolve(
      List<DidlItem> items, int start, List<ProtocolInfo> sinks, {required bool local}) {
    final entries = <QueueEntry>[];
    final unplayable = <DidlItem>[];
    final needRelay = <DidlItem>[];
    var index = 0;
    for (var i = 0; i < items.length; i++) {
      final res = ResourceSelector.select(items[i], sinks, preference: preference);
      if (res == null) {
        unplayable.add(items[i]);
        continue;
      }
      var chosen = res;
      // A copy on this phone comes first when the server is out of reach:
      // it needs no home connection at all, so it plays with home down.
      final copy = local ? null : copyForRenderer?.call(res, sinks);
      if (copy != null) {
        chosen = copy;
      } else if (!local && HomeProxy.isHomeUrl(res.uri)) {
        // A home URL is loopback: it means this phone, so to a renderer it
        // would mean the renderer itself. At that home, the renderer can
        // fetch the server's own address. Elsewhere it needs one this phone
        // serves on the local network, which takes the user's permission.
        final direct = relay?.directUrlFor(res.uri);
        final via = direct ?? relay?.urlFor(res.uri);
        if (via == null) {
          needRelay.add(items[i]);
          continue;
        }
        chosen = res.withUri(via);
      }
      if (i <= start) index = entries.length;
      entries.add(QueueEntry(items[i], chosen, copiedFrom: copy == null ? null : res.uri));
    }
    return _Resolved(entries, index, unplayable, needRelay);
  }

  void _setEntries(List<QueueEntry> entries, {bool keepPending = false}) {
    if (!keepPending) _deferredOutput = null;
    final pending = keepPending && hasPendingQueue ? _currentEntry : null;
    if (_pausedSelection case final choice?) {
      if (!entries.contains(choice.selected) || !entries.contains(choice.paused)) _pausedSelection = null;
    }
    _entries = entries;
    // Entries are made anew when moving to another output; the order to
    // go back to follows them, and loses what was removed.
    if (_shuffled) _unshuffled = matchOrder(_unshuffled, entries);
    // The relay serves the queue and nothing else, so a URL that leaks off
    // this network is worth only what is playing.
    relay?.setQueue(entries);
    queue.add([for (final e in entries) _mediaItem(e)]);
    _saveSoon();
    // A restored queue has no output reporting the new position after an
    // edit. Follow the same occurrence or the next row if it was removed.
    if (pending != null) {
      final index = entries.indexOf(pending);
      if (index == _pendingIndex) return;
      _pendingIndex = index >= 0 ? index : math.min(_pendingIndex, entries.length - 1);
      if (index < 0) _pendingPosition = Duration.zero;
      _publish(_output.state, refreshItem: index < 0);
    }
  }

  /// Moves playback to [next], carrying over the queue and position.
  /// Resources are chosen again, since the new output may accept
  /// different formats.
  ///
  /// A playing phone hands its track to the WiiM. A paused phone keeps
  /// its queue ready on the selected WiiM until the listener presses Play.
  Future<void> switchOutput(Output next, {Future<Output?> Function()? requestRelay}) async {
    final prev = _output;
    final selected = pendingRenderer.value;
    if (selected?.udn == next.id && next is RendererOutput && !identical(next, prev)) {
      if (!connectingRenderer) {
        await adopt(next);
      } else if (!identical(next, prev)) {
        _release(next);
      }
      return;
    }
    final abandoned = _unconfirmed;
    final checking = connectingRenderer;
    _endSelection();
    if (abandoned != null && selected != null && !checking) {
      final cleanup = RendererOutput(selected);
      unawaited(cleanup.stopHandoff(abandoned.token, allowed: () => _canStopAbandoned(cleanup))
          .whenComplete(() => _release(cleanup)));
    }
    final restoring = next.id == restoredOutputId && !localPlaybackActive;
    if (!restoring) restoringOutput.value = null;
    if (!identical(prev, next) && next is RendererOutput) {
      pendingRenderer.value = next.renderer;
    }
    if (restoring || (!identical(prev, next) && prev.id == next.id && prev is RendererOutput)) {
      await adopt(next, userSelected: true);
      return;
    }
    await _switchTo(next, requestRelay: requestRelay);
  }

  bool _deferSwitch(Output next) {
    if (next is! RendererOutput || !next.connectionLost.value) return false;
    pendingRenderer.value ??= next.renderer;
    return true;
  }

  void _endSelection() {
    if (_unconfirmed != null) relay?.setQueue(_entries);
    _unconfirmed = null;
    pendingRenderer.value = null;
  }

  bool _canStopAbandoned(RendererOutput out) => _output.id != out.id && pendingRenderer.value?.udn != out.id;

  Future<bool> _switchTo(Output next, {Future<Output?> Function()? requestRelay}) async {
    final prev = _output;
    final request = _beginOutputRequest();
    var selected = false;
    try {
      if (prev.id == next.id) {
        if (next.isLocal) {
          _lastPlayedOn = null;
          _deferredOutput = null;
        }
        _saveSoon();
        return true;
      }
      final wiim = next is RendererOutput && next.renderer.strategy == QueueStrategy.wiim;
      final bringingQueue = wiim && prev.isLocal && _entries.isNotEmpty;
      final attached = await _prepareOutput(next, follow: _entries.isEmpty,
          userSelected: true, probeOnly: wiim || _stagedFor == next.id);
      if (_outputRequest != request || _deferSwitch(next)) return false;

      final sinks = _entries.isNotEmpty && (attached == null || (wiim && prev.isLocal)) ? await next.sinks() : null;
      if (_outputRequest != request) return false;
      // The source may have advanced while the WiiM or its format list was unavailable.
      final index = _currentIndex;
      final position = _currentPosition;
      final playing = prev.state.playing;
      final handoff = wiim && prev.isLocal && playing;
      final items = [for (final e in _entries) e.item];
      var transfer = sinks != null && (attached == null || handoff) ? _resolve(items, index, sinks, local: next.isLocal) : null;
      if (handoff) {
        if (transfer != null && transfer.needRelay.contains(_currentEntry?.item)) {
          if (requestRelay == null) throw StateError('The current track needs permission to play through this device.');
          pendingRenderer.value = null;
          final fresh = await requestRelay();
          if (fresh == null) {
            if (_outputRequest == request) _endSelection();
            return false;
          }
          if (_outputRequest != request || !identical(_output, prev) || fresh.id != next.id) {
            if (!identical(fresh, _output)) _release(fresh);
            return false;
          }
          if (fresh is RendererOutput) pendingRenderer.value = fresh.renderer;
          return await _switchTo(fresh);
        }
        if (next.renderer.strategy != QueueStrategy.wiim || transfer == null || transfer.entries.isEmpty ||
            !identical(transfer.entries[transfer.index].item, _currentEntry?.item)) {
          throw StateError('${next.name} cannot play the current track.');
        }
        transfer = await _startHandoff(next, transfer, request);
        if (transfer == null) return false;
        if (_outputRequest != request) return false;
      }
      try {
        // On return the phone must show the transferred queue as pending.
        if (prev.isLocal && !handoff) {
          await prev.clear();
        } else if (!prev.isLocal && _loaded) {
          await prev.stop();
        }
      } on Object {
        // The old renderer may already be gone.
      }
      if (_outputRequest != request) return false;
      selected = true;
      _leftOutSwitch = null;
      if (transfer == null) {
        skipped = needRelay = const [];
        _showQueue(next, _entries, index, position, attached: attached);
      } else {
        final resume = playing && (!wiim || handoff);
        _stagedFor = bringingQueue && !playing ? next.id : null;
        await _finishSwitch(next, transfer, items, index, position, resume, started: handoff);
      }
      return true;
    } catch (error) {
      if (_outputRequest == request && pendingRenderer.value?.udn == next.id &&
          (isRendererConnectionError(error) ||
              (error is UpnpActionException && error.code == null))) {
        return false;
      }
      if (_outputRequest == request) _endSelection();
      rethrow;
    } finally {
      _endOutputRequest(request);
      if (!selected && !identical(next, _output)) _release(next);
    }
  }

  Future<_Resolved?> _startHandoff(RendererOutput next, _Resolved transfer, Object request) async {
    final before = _entries;
    final current = _currentEntry!;
    final selection = pendingRenderer.value;
    Duration position() {
      if (_outputRequest != request || !_stillPlaying(before, current)) {
        throw StateError('Playback changed during the handoff.');
      }
      return _output.state.position;
    }

    // The renderer may shuffle the queue as it starts, before _listen owns it.
    List<QueueEntry>? order;
    next.onOrderChanged = (entries, _) => order = entries;
    relay?.setQueue(transfer.entries);
    try {
      await _loadOutput(next, transfer.entries, transfer.index, handoffPosition: position);
      position();
      await localOutput.clear();
      if (_outputRequest != request) throw StateError('The selected output changed during the handoff.');
      return order == null ? transfer : _Resolved(order!, next.state.index, transfer.unplayable, transfer.needRelay);
    } catch (_) {
      final token = next.pendingHandoff;
      if (token != null && selection != null && identical(pendingRenderer.value, selection)) {
        // Play reached the wire. Recovery may read the queue and finish this
        // transfer, but must never upload it or send Play a second time.
        _unconfirmed = _UnconfirmedHandoff(token, before, current, transfer);
        return null;
      }
      if (token != null) {
        await next.stopHandoff(token, allowed: () => _canStopAbandoned(next));
        return null;
      }
      if (_outputRequest == request || _outputRequest == null) relay?.setQueue(_entries);
      if (_outputRequest != request || !_stillPlaying(before, current)) {
        if (selection != null && identical(pendingRenderer.value, selection)) _endSelection();
        return null;
      }
      rethrow;
    }
  }

  bool _stillPlaying(List<QueueEntry> entries, QueueEntry entry) =>
      _output.isLocal && _output.state.playing && identical(_entries, entries) && identical(_currentEntry, entry);

  Future<bool> _confirmHandoff(RendererOutput out, _UnconfirmedHandoff pending, Object request) async {
    await out.setRepeat(_repeat);
    final order = await out.confirmHandoff(pending.token, shuffle: _shuffled);
    if (order == null) return false;
    if (!identical(_unconfirmed, pending)) {
      if (_canStopAbandoned(out)) await out.stop();
      return false;
    }
    bool current() => _outputRequest == request && _stillPlaying(pending.source, pending.entry);
    if (!current()) {
      // We just proved this is our abandoned occurrence.
      try {
        await out.stop();
      } finally {
        if (identical(_unconfirmed, pending)) _endSelection();
      }
      return false;
    }
    final position = _output.state.position;
    bool canStop() => identical(_unconfirmed, pending) || _canStopAbandoned(out);
    try {
      if (position > Duration.zero) await out.seek(position);
    } on UpnpActionException catch (error) {
      if (error.code == null) rethrow; // The Seek reply may have been lost.
      await out.stopHandoff(pending.token, allowed: canStop);
      if (identical(_unconfirmed, pending)) _endSelection();
      rethrow;
    }
    if (!current()) {
      await out.stopHandoff(pending.token, allowed: canStop);
      if (identical(_unconfirmed, pending)) _endSelection();
      return false;
    }
    await localOutput.clear();
    if (_outputRequest != request || !identical(_unconfirmed, pending)) return false;
    final resolved = _Resolved(order, out.state.index, pending.transfer.unplayable, pending.transfer.needRelay);
    await _finishSwitch(out, resolved, [for (final e in pending.source) e.item],
        pending.source.indexOf(pending.entry), position, true, started: true);
    return true;
  }

  Future<void> _finishSwitch(Output out, _Resolved transfer, List<DidlItem> items, int index,
      Duration position, bool playing, {required bool started}) async {
    _leftOutSwitch = transfer.needRelay.isEmpty ? null : (items: items, index: index, position: position, playing: playing);
    final currentLeftOut = index >= 0 && index < items.length && transfer.needRelay.contains(items[index]);
    await _carryOver(out, transfer, position, playing && !started && !currentLeftOut);
  }

  /// What the last output switch carried over, while part of it was left
  /// out for want of this phone's relay.
  ({List<DidlItem> items, int index, Duration position, bool playing})? _leftOutSwitch;

  /// Moves over again what the last output switch left out, once the relay
  /// has been allowed. Does nothing if the switch left nothing out.
  Future<void> carryOverLeftOut() async {
    final s = _leftOutSwitch;
    _leftOutSwitch = null;
    if (s == null) return;
    final out = _output;
    final r = _resolve(s.items, s.index, await out.sinks(), local: out.isLocal);
    if (!identical(out, _output)) return;
    await _carryOver(out, r, s.position, s.playing);
  }

  Future<void> _carryOver(Output out, _Resolved r, Duration position, bool play) async {
    skipped = r.unplayable;
    needRelay = r.needRelay;
    _showQueue(out, r.entries, r.entries.isEmpty ? -1 : r.index, position);
    if (play && r.entries.isNotEmpty) await _loadOutput(out, r.entries, r.index, position: position);
  }

  void _showQueue(Output out, List<QueueEntry> entries, int pending, Duration position,
      {List<QueueEntry>? attached, bool park = false}) {
    final previous = _output;
    final changed = !identical(out, previous);
    if (changed) {
      unawaited(_sub?.cancel());
      _output = out;
      _lastIndex = -1;
    }
    // A matching saved queue keeps its origin across reconnections.
    _followingRendererQueue = attached != null && out is RendererOutput &&
        (out.importedQueue || _followingRendererQueue);
    _pausedSelection = null;
    _pendingIndex = attached == null ? pending : -1;
    _pendingPosition = position;
    if (_stagedFor != out.id) _stagedFor = null;
    if (_lastPlayedOn != out.id) _lastPlayedOn = null;
    if (park) _parkRenderer(pending, position);
    _setEntries(attached ?? entries);
    _publish(out.state, refreshItem: true);
    if (!changed) return;
    _listen();
    restoringOutput.value = null;
    _endSelection();
    outputListenable.value = out;
    _release(previous);
  }

  void _release(Output out) {
    if (!out.isLocal) unawaited(out.dispose().timeout(const Duration(seconds: 3), onTimeout: () {}).catchError((_) {}));
  }

  void _listen() {
    final out = _output;
    if (out is RendererOutput) {
      out.onOrderChanged = (entries, index) {
        if (!identical(out, _output)) return;
        _setEntries(entries);
        _publish(out.state, at: index);
      };
    }
    _sub = out.states.listen((state) {
      if (!identical(out, _output)) return;
      if (_pausedSelection case final choice?) {
        // An unchanged pause is only a poll. A hardware resume, track
        // change or seek within our own queue supersedes the preview.
        if (!state.paused || state.index < 0 || !identical(_entries.elementAtOrNull(state.index), choice.paused) ||
            (state.position - choice.position).abs() > const Duration(seconds: 1)) {
          _pausedSelection = null;
        }
      }
      if (state.detachedIndex case final index? when index >= 0 && index < _entries.length) {
        _parkRenderer(index, state.position);
        saveNow();
      }
      _publish(state);
    });
    if (out is! RendererOutput) unawaited(out.setRepeat(_repeat).catchError((Object _) {}));
    _followVolume();
  }

  VoidCallback? _unfollowVolume;
  Output? _volumeTarget;

  Output? get _volumeOutput {
    final out = _output;
    if (out is RendererOutput && !out.followsVolume) return null;
    return lastPlayedOnRenderer ? localOutput : out;
  }

  /// Silence the old bridge before discovery can yield to phone volume events.
  void suspendWiiMVolume() {
    if (_output case final RendererOutput out when _isWiiM(out)) {
      out.releaseVolume();
      _followVolume();
    }
  }

  /// While a renderer plays, the side buttons change its volume, not the
  /// phone's.
  void _followVolume() {
    final target = _volumeOutput;
    if (identical(target, _volumeTarget)) return;
    _volumeTarget = target;
    _unfollowVolume?.call();
    _unfollowVolume = null;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      unawaited(_followVolumeIos(target));
    } else if (defaultTargetPlatform == TargetPlatform.android) {
      _followVolumeAndroid(target);
    }
  }

  /// Android has a remote volume for this: the system's volume panel and
  /// the side buttons then show and change the renderer's volume.
  void _followVolumeAndroid(Output? out) {
    if (out is! RendererOutput) {
      androidPlaybackInfo.add(LocalAndroidPlaybackInfo());
      return;
    }
    void update() {
      final v = out.volume.value;
      androidPlaybackInfo.add(v == null
          ? LocalAndroidPlaybackInfo()
          : RemoteAndroidPlaybackInfo(
              volumeControlType: AndroidVolumeControlType.absolute, maxVolume: 100, volume: v));
    }

    out.volume.addListener(update);
    _unfollowVolume = () => out.volume.removeListener(update);
    update();
  }

  /// The phone's volume from before a renderer took over, put back when
  /// playback returns to the phone.
  double? _phoneVolume;

  /// iOS has no remote volume. Instead, while a renderer plays, the phone's
  /// volume stands for the renderer's, as in mConnect and foobar2000: the
  /// side buttons, Control Center and the lock screen move it, and Minstrel
  /// passes it on; changes on the renderer's side move it back. All the
  /// phone plays then is silence (see [KeepAlive]), so its own level
  /// doesn't matter.
  Future<void> _followVolumeIos(Output? out) async {
    if (out is! RendererOutput) {
      final v = _phoneVolume;
      _phoneVolume = null;
      if (out != null && v != null) await SystemVolume.set(v);
      return;
    }
    final previous = _phoneVolume ?? await SystemVolume.get();
    if (_volumeOutput != out || _unfollowVolume != null) return;
    _phoneVolume ??= previous;
    var fromPhone = false;
    // What Minstrel last set the phone to. iOS reports that back as a
    // change, rounded to its own steps; passing it on would move the
    // renderer away from the level just read from it, perhaps while its
    // knob is still turning.
    double? pushed;
    var pushedAt = DateTime(0);
    void toPhone() {
      final v = out.volume.value;
      if (v == null || fromPhone || _volumeOutput != out) return;
      pushed = out.toSlider(v);
      pushedAt = DateTime.now();
      unawaited(SystemVolume.set(pushed!));
    }

    final sub = SystemVolume.changes.listen((v) {
      if (_volumeOutput != out) return;
      final echo = pushed;
      if (echo != null &&
          (v - echo).abs() <= 1 / 32 &&
          DateTime.now().difference(pushedAt) < const Duration(milliseconds: 1500)) {
        pushed = null;
        return;
      }
      fromPhone = true;
      out.setVolume(out.fromSlider(v));
      fromPhone = false;
    });
    out.volume.addListener(toPhone);
    _unfollowVolume = () {
      out.volume.removeListener(toPhone);
      unawaited(sub.cancel());
    };
    toPhone();
  }

  @override
  Future<void> androidSetRemoteVolume(int volumeIndex) async {
    if (_volumeOutput case final RendererOutput out) out.setVolume(volumeIndex);
  }

  @override
  Future<void> androidAdjustRemoteVolume(AndroidVolumeDirection direction) async {
    if (_volumeOutput case final RendererOutput out) out.stepVolume(direction.index);
  }

  /// [at] publishes a queue position the output hasn't reached yet, for a
  /// queue just replaced: until it loads, the output's own index still
  /// counts tracks in the queue before it.
  void _publish(OutputState s, {int? at, bool refreshItem = false}) {
    final out = _output;
    if (_lastPlayedOn == out.id && (s.index >= 0 || _stagedFor == null)) {
      _lastPlayedOn = null;
    }
    _followVolume();
    final parked = lastPlayedOnRenderer;
    final active = s.playing || s.buffering;
    final remote = _keepAlive != null && out is RendererOutput && s.error == null && s.index >= 0;
    _keepAlive?.update(active: remote, playing: active);
    final selected = _pausedSelection != null;
    final index = selected ? _currentIndex : at ?? _shownIndex ?? (s.index >= 0 ? s.index : _pendingIndex);
    final settled = !selected && at == null && _shownIndex == null && s.index >= 0;
    if (settled) _reshuffleIfRoundAgain(index);
    final hasItem = index >= 0 && index < _entries.length;
    // A silent player can stop without an interruption notification. Try
    // once on that edge, never repeatedly while another app has the audio.
    final live = remote && hasItem && !_carConnected && s.playing && !out.connectionLost.value;
    final sync = live && _keepAlive.playing;
    if (live && _sessionReady && !sync) unawaited(_keepAlive.recover());
    // Send the item and controls together when the session is ready again.
    final resumed = sync && !_sessionReady;
    _sessionReady = sync;
    // Players learn a track's length only after it starts, and may report
    // zero until then (ExoPlayer at a gapless switch, renderers before the
    // next track's first poll): zero means not known yet.
    final reported = settled ? _known(s.duration) : null;
    final sent = playbackState.valueOrNull;
    if (hasItem &&
        (refreshItem || resumed || sent?.queueIndex != index ||
            mediaItem.value?.id != _entries[index].resource.uri.toString())) {
      mediaItem.add(_mediaItem(_entries[index], reported));
    } else if (hasItem && reported != null && mediaItem.value?.duration != reported) {
      mediaItem.add(mediaItem.value!.copyWith(duration: reported));
    } else if (!hasItem && refreshItem) {
      mediaItem.add(null);
    }
    // Only once it is really playing: a track skipped past is not one
    // anybody wants kept on the phone.
    if (!_followingRendererQueue && hasItem && at == null && active) {
      final started = _entries[index];
      final id = started.resource.uri.toString();
      if (_noted != id) {
        _noted = id;
        onPlayed?.call(started);
      }
    }
    // A route loss can pause the native player without calling pause().
    // The phone may suspend the app before a delayed write gets a turn.
    if (out.isLocal && settled && hasItem && sent?.playing == true && !s.playing && !s.completed && s.error == null) {
      saveNow();
    } else if (index != _savedIndex ||
        (s.playing && DateTime.now().difference(_savedAt) > const Duration(seconds: 15))) {
      _saveSoon();
    }
    final position = s.index >= 0 && !selected ? s.position : _pendingPosition;
    if (positions.valueOrNull != position) positions.add(position);
    final next = PlaybackState(
      controls: parked ? const [] : [
        MediaControl.skipToPrevious,
        s.playing ? MediaControl.pause : MediaControl.play,
        MediaControl.skipToNext,
        // Android Auto and Android's media controls show these; iOS and
        // CarPlay use the system actions below instead.
        // Android has room for two of these. Off the car, close takes
        // repeat's place; repeat is still in the app's player.
        if (_modesOffered && Platform.isAndroid) _shuffled ? _shuffleOn : _shuffleOff,
        if (_modesOffered && Platform.isAndroid && (_carConnected || onExit == null))
          switch (_repeat) { QueueRepeat.off => _repeatOff, QueueRepeat.all => _repeatAll, QueueRepeat.one => _repeatOne },
        if (!_carConnected && onExit != null) _close,
      ],
      systemActions: parked ? const {} : {
        // iOS can ask for either command or the headset toggle while it
        // switches from the local audio session to the renderer's state.
        if (remote && hasItem) ...[MediaAction.play, MediaAction.pause, MediaAction.playPause],
        MediaAction.seek,
        MediaAction.skipToQueueItem,
        MediaAction.playFromMediaId,
        MediaAction.playFromSearch,
        if (_modesOffered) ...[MediaAction.setRepeatMode, MediaAction.setShuffleMode],
      },
      repeatMode: switch (_repeat) {
        QueueRepeat.off => AudioServiceRepeatMode.none,
        QueueRepeat.all => AudioServiceRepeatMode.all,
        QueueRepeat.one => AudioServiceRepeatMode.one,
      },
      shuffleMode: _shuffled ? AudioServiceShuffleMode.all : AudioServiceShuffleMode.none,
      androidCompactActionIndices: parked ? const [] : const [0, 1, 2],
      processingState: s.error != null
          ? AudioProcessingState.error
          : s.completed
              ? AudioProcessingState.completed
              : s.buffering
                  ? AudioProcessingState.buffering
                  : s.index >= 0
                      ? AudioProcessingState.ready
                      : AudioProcessingState.idle,
      playing: s.playing,
      // Still while a track loads: the session moves the position on by
      // this speed between states, and none come while the player waits
      // for data, so a car counted on through the silence of a track that
      // was slow to arrive over a weak mobile connection.
      speed: s.buffering ? 0.0 : 1.0,
      updatePosition: position,
      queueIndex: hasItem ? index : null,
      errorMessage: s.error,
    );
    // The player reports its position several times a second. The session
    // needs none of that: it carries the position forward by itself from
    // the last state while playing. And a head unit redraws its queue on
    // every state it is sent, throwing the driver's scroll back each time,
    // several times a second, so the queue could not be scrolled at all.
    //
    // A renderer can report Play before iOS starts the silent player.
    // Keep Now Playing in step once per advancing second, without
    // polling again or refreshing the car queue on position ticks.
    if (sent == null || resumed || (sync && position.inSeconds > sent.updatePosition.inSeconds) ||
        !onlyTimePassed(sent, next)) {
      playbackState.add(next);
    }
  }

  static final _shuffleOff =
      MediaControl.custom(androidIcon: 'drawable/minstrel_shuffle_off', label: 'Shuffle', name: _shuffleAction);
  static final _shuffleOn =
      MediaControl.custom(androidIcon: 'drawable/minstrel_shuffle', label: 'Shuffle off', name: _shuffleAction);
  static final _repeatOff =
      MediaControl.custom(androidIcon: 'drawable/minstrel_repeat_off', label: 'Repeat', name: _repeatAction);
  static final _repeatAll =
      MediaControl.custom(androidIcon: 'drawable/minstrel_repeat', label: 'Repeat one', name: _repeatAction);
  static final _close = MediaControl.custom(androidIcon: 'drawable/minstrel_close', label: 'Stop and close', name: _closeAction);
  static final _repeatOne =
      MediaControl.custom(androidIcon: 'drawable/minstrel_repeat_one', label: 'Repeat off', name: _repeatAction);

  /// Where playback is, as often as the output reports it: for this app's
  /// own progress bars, since [playbackState] goes out only when something
  /// other than time passing has changed.
  final positions = BehaviorSubject<Duration>.seeded(Duration.zero);

  static Duration? _known(Duration? d) => d != null && d > Duration.zero ? d : null;

  MediaItem _mediaItem(QueueEntry e, [Duration? duration]) {
    final i = e.item;
    final composer = i.composer;
    return MediaItem(
      id: e.resource.uri.toString(),
      title: i.title,
      artist: i.performer,
      album: i.album,
      artUri: i.albumArt,
      duration: duration ?? _known(e.resource.duration) ?? _known(i.duration),
      displaySubtitle: composer != null ? '$composer · ${i.performer ?? ''}' : i.performer,
      extras: {
        'format': e.resource.formatLabel,
        if (i.otherFormats(e.resource) case final other when other.isNotEmpty) 'otherFormats': other.join(', '),
        'composer': ?composer,
      },
    );
  }

  @override
  Future<void> play() async {
    if (_output case final RendererOutput out when _pausedSelection != null) {
      await out.playSelection(_currentIndex, _pendingPosition);
      return;
    }
    if (!_loaded && _entries.isNotEmpty) return _loadPending();
    if (!_loaded && _isWiiM(_output)) return;
    if (_loaded && restoredOutputId != null) {
      _outputRequest = null;
      restoringOutput.value = null;
    }
    await _output.play();
  }

  @override
  Future<void> pause() async {
    if (lastPlayedOnRenderer) return;
    await _output.pause();
    _saveSoon();
  }
  @override
  Future<void> stop() async {
    if (!lastPlayedOnRenderer) await _output.stop();
    await super.stop();
  }

  /// Swiped away from recent apps (Android). While anything plays, on the
  /// phone or a network player, this keeps the app and its lock-screen
  /// controls; once paused or stopped, it exits.
  @override
  Future<void> onTaskRemoved() async {
    final s = _output.state;
    if (s.playing || s.buffering || onExit == null) return;
    await onExit!();
  }

  /// Takes down the notification and the playback service without telling
  /// the output to stop.
  Future<void> closeSession() async {
    _saveTimer?.cancel();
    await _sub?.cancel();
    _sub = null;
    await super.stop();
  }

  @override
  Future<void> seek(Duration position, {bool fromPlayer = false}) async {
    // The in-app slider can edit the next start position. Ignore stale
    // system commands after another controller has taken over.
    if (lastPlayedOnRenderer && !fromPlayer) return;
    if (_loaded && _pausedSelection == null) {
      await _output.seek(position);
    } else {
      _pendingPosition = position;
      _publish(_output.state);
    }
    _saveSoon();
  }

  /// True while a queue is shown but not loaded into the output.
  bool get hasPendingQueue => !_loaded && _entries.isNotEmpty;

  @override
  Future<void> skipToQueueItem(int index) {
    if (lastPlayedOnRenderer) return Future.value();
    _outputRequest = null;
    _pausedSelection = null;
    return _loaded ? _output.skipTo(index) : _loadPending(index);
  }

  Future<void> _skip(int index) async {
    // A stopped or displaced queue is an explicit request to start ours.
    if (!_loaded) return _loadPending(index);
    final out = _output;
    if (out.state.paused) {
      // The local decoder can move silently. A renderer's skip command
      // can start playback, so leave it untouched until Play.
      if (out.isLocal) return skipToQueueItem(index);
      final s = out.state;
      if (s.index >= _entries.length) return;
      _pausedSelection = (selected: _entries[index], paused: _entries[s.index], position: s.position);
      _pendingPosition = Duration.zero;
      _publish(out.state, refreshItem: true);
      _saveSoon();
      return;
    }
    final stopped = !out.state.playing && !out.state.buffering;
    await skipToQueueItem(index);
    if (stopped && identical(out, _output) && _loaded && !_isWiiM(out) && !out.state.playing) {
      await out.play();
    }
  }

  @override
  Future<void> skipToNext() async {
    final i = _currentIndex;
    if (i + 1 < _entries.length) {
      await _skip(i + 1);
    } else if (_repeat == QueueRepeat.all && _entries.isNotEmpty) {
      await _skip(0);
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (_entries.isEmpty) return;
    final s = _output.state;
    final i = _currentIndex;
    if ((s.playing || s.paused) && (_currentPosition > const Duration(seconds: 3) || (i <= 0 && _repeat != QueueRepeat.all))) {
      if (s.paused) return _skip(i);
      await _output.seek(Duration.zero);
    } else if (i <= 0 && _repeat == QueueRepeat.all) {
      await _skip(_entries.length - 1);
    } else {
      await _skip(math.max(0, i - 1));
    }
  }
}

/// [entries] in the order of [order]: each matched by the entry itself,
/// else its item (entries are made anew for another output), else its URL;
/// entries [order] doesn't account for go last, in their own order.
@visibleForTesting
List<QueueEntry> matchOrder(List<QueueEntry> order, List<QueueEntry> entries) {
  final byEntry = Map<QueueEntry, List<int>>.identity();
  final byItem = Map<DidlItem, List<int>>.identity();
  final byUri = <String, List<int>>{};
  for (var i = 0; i < entries.length; i++) {
    (byEntry[entries[i]] ??= []).add(i);
    (byItem[entries[i].item] ??= []).add(i);
    (byUri[entries[i].resource.uri.toString()] ??= []).add(i);
  }
  final used = List.filled(entries.length, false);
  int? take(List<int>? at) {
    for (final i in at ?? const <int>[]) {
      if (!used[i]) return i;
    }
    return null;
  }

  final out = <QueueEntry>[];
  for (final o in order) {
    final i = take(byEntry[o]) ?? take(byItem[o.item]) ?? take(byUri[o.resource.uri.toString()]);
    if (i == null) continue;
    used[i] = true;
    out.add(entries[i]);
  }
  for (var i = 0; i < entries.length; i++) {
    if (!used[i]) out.add(entries[i]);
  }
  return out;
}

/// What [MinstrelAudioHandler._resolve] made of a request: the playable
/// entries, where the requested start landed among them, and the two
/// separate reasons an item didn't make it.
class _Resolved {
  final List<QueueEntry> entries;
  final int index;
  final List<DidlItem> unplayable;
  final List<DidlItem> needRelay;

  const _Resolved(this.entries, this.index, this.unplayable, this.needRelay);
}

class _UnconfirmedHandoff {
  final WiiMHandoff token;
  final List<QueueEntry> source;
  final QueueEntry entry;
  final _Resolved transfer;

  const _UnconfirmedHandoff(this.token, this.source, this.entry, this.transfer);
}

/// Whether [next] says nothing [sent] didn't: the same track, state and
/// controls, and a position where [sent]'s would have carried on to, within
/// a second, which is how far a seek has to move to count.
@visibleForTesting
bool onlyTimePassed(PlaybackState sent, PlaybackState next) {
  if (sent.playing != next.playing ||
      sent.processingState != next.processingState ||
      sent.queueIndex != next.queueIndex ||
      sent.errorMessage != next.errorMessage ||
      sent.speed != next.speed ||
      sent.repeatMode != next.repeatMode ||
      sent.shuffleMode != next.shuffleMode ||
      !listEquals(sent.controls, next.controls) ||
      !setEquals(sent.systemActions, next.systemActions)) {
    return false;
  }
  final expected =
      sent.playing ? sent.updatePosition + next.updateTime.difference(sent.updateTime) * sent.speed : sent.updatePosition;
  return (next.updatePosition - expected).abs() < const Duration(seconds: 1);
}
